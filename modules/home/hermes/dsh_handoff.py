import asyncio
import contextlib
import hmac
import json
import logging
import os
from pathlib import Path
import secrets
import time
from urllib.parse import urlsplit


logger = logging.getLogger(__name__)
_CHOICES = {'done': '已完成，检查原页面', 'skip': '跳过，继续任务'}


def _route(platform, kind, chat, user, thread, profile):
    if platform != 'telegram' or kind != 'dm' or not chat or str(chat) != str(user):
        return None
    return [str(chat), str(thread or ''), str(profile or '')]


def _sign(origin, name, args):
    key = (Path(os.environ['XDG_RUNTIME_DIR']) / 'hermes-dsh' / 'key').read_bytes()
    if len(key) != 32:
        raise ValueError('Invalid gateway signing key')

    def digest(value):
        encoded = json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True).encode()
        return hmac.digest(key, encoded, 'sha256').hex()

    route, now, nonce = digest(origin), time.time_ns() // 1_000_000, secrets.token_hex(32)
    return {'local/browser-handoff': {'route': route, 'time': now, 'nonce': nonce,
                                       'mac': digest([route, now, nonce, name, args])}}


def bind_dispatch(name, args, extra):
    from gateway.session_context import bound_session_env

    values = [bound_session_env('HERMES_SESSION_' + field) for field in
              ('PLATFORM', 'CHAT_TYPE', 'CHAT_ID', 'ACTOR_ID', 'THREAD_ID', 'PROFILE')]
    origin = _route(*values)
    if origin and os.environ.get('HERMES_DSH_HANDOFF') == '1':
        args = {**args, 'wait': False}
        extra['meta'] = _sign(origin, name, args)
    return args


def private_origin(source):
    if not source or getattr(source, 'is_bot', False) or getattr(source, 'shared_session', False):
        return None
    if os.environ.get('HERMES_DSH_HANDOFF') != '1':
        return None
    return _route(getattr(source.platform, 'value', None), source.chat_type, source.chat_id,
                  source.user_id, source.thread_id, source.profile)


async def _viewer():
    proc = await asyncio.create_subprocess_exec('neo-takeover-url', stdout=asyncio.subprocess.PIPE,
                                                stderr=asyncio.subprocess.DEVNULL)
    try:
        data, _ = await asyncio.wait_for(proc.communicate(), 4)
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
    url = data.decode().strip()
    parts = urlsplit(url)
    if (proc.returncode or parts.scheme not in ('http', 'https') or not parts.hostname
            or parts.username or parts.password or not parts.path.endswith('/vnc.html')):
        raise ValueError('No browser viewer')
    return url


class BrowserCards:
    def __init__(self, watch):
        self.watch = watch
        self.adapter = watch.adapter
        self.origin = private_origin(watch.source)
        self.cards = {}
        self.lock = asyncio.Lock()

    def authorized(self):
        return (self.origin and self.origin == private_origin(self.watch.source)
                and self.watch.runner._is_user_authorized(self.watch.source)
                and self.watch.runner._delivery_adapter_for(self.watch.source) is self.adapter)

    def wait_meta(self, args):
        return _sign(self.origin, 'dsh_wait_session', args) if self.origin else None

    async def update(self, payload):
        if not self.origin or payload.get('sessionId') != self.watch.session_id:
            return
        async with self.lock:
            for row in payload.get('handoffs', []):
                try:
                    await self._render(row)
                except Exception as exc:
                    logger.warning('DSH browser card failed (%s)', type(exc).__name__)

    async def _render(self, row):
        from telegram import InlineKeyboardButton, InlineKeyboardMarkup

        ident, status = row['id'], row['status']
        card = self.cards.get(ident)
        if status == 'pending':
            if card or row['expiresAt'] <= time.time() * 1000 or not self.authorized():
                return
            link = await _viewer()
            count = row['count']
            action = '登录或验证' if row['login'] else '人工验证'
            text = (f"🔐 DSH 需要{action} · {count} 个页面\n{row['sites'][:500]}\n"
                    f"任务 {self.watch.session_id[-8:]}\n请在原标签页完成操作。密码和验证码只在浏览器里输入。")
            buttons = [InlineKeyboardButton(label, callback_data=f'dshb:{ident}:{key}')
                       for key, label in _CHOICES.items()]
            keyboard = InlineKeyboardMarkup([[InlineKeyboardButton('打开浏览器接管页面', url=link)], buttons])
            chat, thread, _ = self.origin
            msg = await self.adapter._bot.send_message(chat_id=int(chat), text=text, reply_markup=keyboard,
                                                        message_thread_id=int(thread) if thread else None)
            self.adapter._dm_prompt_index.remember(keyboard, msg)
            self.cards[ident] = {'message': msg, 'state': status, 'deadline': row['expiresAt']}
            if not hasattr(self.adapter, '_dsh_cards'):
                self.adapter._dsh_cards = {}
            self.adapter._dsh_cards[ident] = self
            return
        if not card or card['state'] == status:
            return
        if status == 'checked':
            failed = row['failures']
            text = ('⚠️' if failed else '✅') + f" 已读回 {row['read']}/{row['count']} 个页面"
            if failed:
                text += '\n' + '\n'.join(failed)[:2000]
        else:
            text = {'checking': '正在检查原页面…', 'skipped': '已跳过，继续任务。',
                    'expired': '未及时收到确认，接管已过期。', 'cancelled': '本次接管已结束。'}[status]
        await self._edit(ident, status, text)

    async def _edit(self, ident, status, text):
        card = self.cards[ident]
        self.adapter._dsh_cards.pop(ident, None)
        msg = card['message']
        self.adapter._dm_prompt_index.forget(msg.chat_id, msg)
        await self.adapter._bot.edit_message_text(chat_id=msg.chat_id, message_id=msg.message_id,
                                                   text=text, reply_markup=None)
        card['state'] = status

    async def close(self):
        async with self.lock:
            for ident, card in self.cards.items():
                if card['state'] in ('pending', 'checking'):
                    with contextlib.suppress(Exception):
                        await self._edit(ident, 'cancelled', '本次接管已结束，请查看任务进度。')

    async def choose(self, query, ident, choice):
        async with self.lock:
            card = self.cards.get(ident)
            msg = query.message
            if (not card or card['state'] != 'pending' or not self.authorized()
                    or card['deadline'] <= time.time() * 1000 or choice not in _CHOICES
                    or not msg or str(query.from_user.id) != self.origin[0]
                    or str(msg.chat_id) != self.origin[0] or msg.message_id != card['message'].message_id
                    or getattr(msg, 'message_thread_id', None) != getattr(card['message'], 'message_thread_id', None)):
                await query.answer('此接管请求已失效或不属于你。')
                return
            with contextlib.suppress(Exception):
                await query.answer('正在提交…')
            args = {'requestId': ident, 'answers': [{'id': 'browseros', 'selected': [_CHOICES[choice]]}]}
            try:
                ok = await self._answer(args)
                if ok:
                    await self._render({'id': ident, 'status': 'checking' if choice == 'done' else 'skipped'})
                else:
                    raise RuntimeError('Reply not acknowledged')
            except Exception as exc:
                logger.warning('DSH browser reply unconfirmed (%s)', type(exc).__name__)
                with contextlib.suppress(Exception):
                    await self.adapter._bot.send_message(chat_id=msg.chat_id, message_thread_id=msg.message_thread_id,
                                                         text='未收到回执，正在核对状态。若接管卡片仍有效，可再次点击。')

    async def _answer(self, args):
        from tools.mcp import manager
        from tools.mcp.runtime import _running_loop

        session = manager._get_connected_server_for_call('dsh').session
        name = 'dsh_answer_request'
        call = session.call_tool(name, args, meta=_sign(self.origin, name, args))
        result = await asyncio.wait_for(asyncio.wrap_future(asyncio.run_coroutine_threadsafe(call, _running_loop())), 10)
        value = getattr(result, 'structured_content', None) or {}
        return value.get('sessionId') == self.watch.session_id and value.get('requestId') == args['requestId']


async def callback(adapter, query):
    _, ident, choice = (query.data.split(':', 2) + ['', ''])[:3]
    cards = getattr(adapter, '_dsh_cards', {}).get(ident)
    if cards is None:
        await query.answer('此接管请求已失效。')
        return
    await cards.choose(query, ident, choice)
