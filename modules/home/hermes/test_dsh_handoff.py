import asyncio
import os
import time
from types import SimpleNamespace as Obj
from unittest.mock import AsyncMock, patch

from dm_topic_callbacks import DmPromptIndex
from gateway import dsh_handoff as relay, dsh_watch as watch


async def main():
    source = Obj(platform=Obj(value='telegram'), chat_type='dm', user_id='11', chat_id='11', thread_id='6', profile='demo')
    msg = Obj(chat_id=11, message_id=7, message_thread_id=6)
    bot = Obj(send_message=AsyncMock(return_value=msg), edit_message_text=AsyncMock())
    adapter = Obj(_bot=bot, _dm_prompt_index=DmPromptIndex())
    runner = Obj(_is_user_authorized=lambda _: True, _delivery_adapter_for=lambda _: adapter,
                 _thread_metadata_for_source=lambda _: {})
    job = Obj(source=source, runner=runner, adapter=adapter, session_id='fixture')
    cards = relay.BrowserCards(job)
    cards._answer = AsyncMock(side_effect=[False, True])
    ident = 'a' * 36
    row = dict(id=ident, count=5, sites='example.test', login=False, status='pending', expiresAt=time.time()*1000+60000)
    payload = dict(sessionId=job.session_id, handoffs=[row])
    assert not relay.private_origin(Obj(**{**vars(source), 'chat_type': 'group'}))
    assert watch._bubble_key(source, 'x') != watch._bubble_key(Obj(**{**vars(source), 'thread_id': '7'}), 'x')
    await cards.update({**payload, 'sessionId': 'other'})
    with patch.object(relay, '_viewer', return_value='https://example.test/vnc.html'):
        await asyncio.gather(cards.update(payload), cards.update(payload))
    bot.send_message.assert_awaited_once()
    sent = bot.send_message.await_args.kwargs
    assert sent['chat_id'] == 11 and sent['message_thread_id'] == 6
    data = sent['reply_markup'].inline_keyboard[1][0].callback_data
    assert len(data.encode()) <= 64

    async def click(user=11, message=None):
        query = Obj(message=message, inline_message_id=None, from_user=Obj(id=user), answer=AsyncMock(), data=data)
        await relay.callback(adapter, adapter._dm_prompt_index.track(query, bot))
        query.answer.assert_awaited_once()

    await click(12, msg)
    await click(message=Obj(chat_id=11, message_id=7, message_thread_id=2))
    cards._answer.assert_not_awaited()
    await click()
    assert ident in adapter._dsh_cards
    await asyncio.gather(click(), click())
    assert cards._answer.await_count == 2 and ident not in adapter._dsh_cards
    assert '正在检查' in bot.edit_message_text.await_args.kwargs['text']
    row.update(status='checked', read=4, failures=['example.test · HTTP 401'])
    await cards.update(payload)
    text = bot.edit_message_text.await_args.kwargs['text']
    assert '4/5' in text and '401' in text and '✅' not in text
    await cards.close()

    settling = watch.DshWatch(runner=runner, source=source, session_id='fixture', config={'lines': 2})
    settling.browser_cards = cards
    settling._poll_once = lambda *_: ('{"result":{"status":"error","error":"second failed"}}', None)
    with patch.object(asyncio, 'sleep', AsyncMock()):
        result = await settling._settled({'status': 'completed', 'text': 'first'})
        assert result['status'] == 'error' and result['error'] == 'second failed'

    sending, release, polling, stop = (asyncio.Event() for _ in range(4))
    snapshot, resume = asyncio.Event(), asyncio.Event()
    jobs = []

    async def finish(_, final):
        assert final['text'] != 'stale'
        sending.set()
        await release.wait()

    async def poll(*_):
        if not snapshot.is_set():
            snapshot.set()
            await resume.wait()
            return {'status': 'completed', 'text': 'stale'}
        if not sending.is_set():
            return {'status': 'completed', 'text': 'first'}
        polling.set()
        await stop.wait()
        return {'status': 'completed', 'text': 'second'}

    def schedule(coro, _):
        jobs.append(asyncio.create_task(coro))
        return jobs[-1]

    progress = Obj(_runner=runner, _ctx=Obj(source=source), _schedule=schedule)
    with (patch.object(watch, '_watch_config', return_value=dict(enabled=True, lines=2, edit_seconds=2)),
          patch.object(watch.DshWatch, '_open_bubble', AsyncMock()),
          patch.object(watch.DshWatch, '_poll_loop', poll), patch.object(watch.DshWatch, '_finish', finish)):
        def admit():
            watch.maybe_start(progress, 'dsh_continue_session', '{"result":{"status":"started","sessionId":"x"}}')
        admit()
        await snapshot.wait()
        admit()
        resume.set()
        await sending.wait()
        admit()
        await polling.wait()
        release.set()
        await jobs[0]
        admit()
        assert len(jobs) == 2
        stop.set()
        await jobs[1]
        assert not runner._dsh_watch_tasks
    print('Telegram handoff: DM topic, deduplication, retry, partial readback and concurrent teardown passed')


with patch.dict(os.environ, HERMES_DSH_HANDOFF='1'):
    asyncio.run(asyncio.wait_for(main(), 10))
