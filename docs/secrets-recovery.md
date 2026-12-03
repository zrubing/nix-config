# Secrets 与灾难恢复

> **公开仓库写作规则（先读这条）**
> 本仓库公开在 GitHub，本文及 `docs/` 下任何文档只写**机制、路径、命令**，
> 不写**标识符**：Cloudflare account id、R2 bucket 名与 endpoint、内网/公网 IP、
> 各类 token、密钥指纹、主机与账号的对应关系。需要具体值时用 `<bucket>`、
> `<account-id>` 这类占位符，真值放 clan vars 或 `pass`。
> 判断标准：这条信息被陌生人看到，能不能用来定位、冒充或免密访问？能，就不写。

> 本文只记录「哪把钥匙开哪把锁、怎么开」，**不含任何密钥内容**。
> 出事时按第 5 节走。

## 1. 体系总览

| 体系 | 密文位置 | 解密用的 key | 谁在用 |
|---|---|---|---|
| NixOS 级 sops（本仓库，PQ） | `systems/**/secrets`、`vars/per-machine/zen14/**/secret` | zen14：`/var/lib/sops-nix/pq-key.txt`（host PQ）；nova13：`~/.config/sops/age/keys.txt`（jojo PQ） | `modules/nixos/sops` |
| home 级 sops（本仓库，PQ） | `systems/.../AGENTS.md`、`vars/...` | `~/.config/sops/age/keys.txt`（jojo PQ） | `modules/home/sops` |
| 私有 nix-secrets 仓（仍 X25519） | `secrets/env.yaml`、`*.age` | SSH 派生的 X25519 age 身份 | 两机的 sops-nix 仍引用 |
| clan vars（PQ） | `vars/per-machine/zen14/<generator>/<file>/secret` | 3 个 PQ recipient（zen14 host + jojo@zen14 + jojo@nova13） | `clan/zen14.nix` |
| nix-secrets agenix（仍 X25519） | `*.age` | SSH key | agenix 手动解密 |
| GPG / pass | `~/.local/share/password-store` | GPG subkey | `pass` 命令 |

一句话：**本仓库自己的 sops 文件（`systems/**` + `clan vars`）已经 PQ-only；私有 `nix-secrets` 和 agenix 仍是 X25519，靠 sops-nix 同时加载两套 key 共存。**

## 2. 钥匙

### 2.1 PQ age 身份

- 收件人 `age1pq1...`，私钥 `AGE-SECRET-KEY-PQ-1...`；ML-KEM-768 + X25519 hybrid。
- **不能从 SSH key 派生**，必须单独 `age-keygen -pq` 生成；sops 用 `age.ParseHybridRecipient/Identity` 识别。
- 位置：

| 身份 | 私钥位置 | 公钥写入 |
|---|---|---|
| zen14 host | `/var/lib/sops-nix/pq-key.txt`（root 0600） | `sops/machines/zen14/key.json` |
| jojo@zen14 | `~/.config/sops/age/keys.txt`（0600；含迁移前 X25519 + PQ） | `.sops.yaml`、`sops/users/jojo/key.json` |
| jojo@nova13 | nova13 的 `~/.config/sops/age/keys.txt`（0600；PQ） | `.sops.yaml`、`sops/users/jojo/key.json` |

- 备份：`pq-keys-backup.tar.gz.age`（`age -p` 口令加密），R2 + U 盘各一份。
- **不要**把 PQ 私钥明文入库，也不要只用 X25519/agenix 单层加密后入库；未来量子攻击者可以先破外层拿到 PQ 私钥，等于没迁移。

### 2.2 旧 X25519 身份（仍在用）

- 只用于私有 `nix-secrets` 仓和 agenix 的旧文件；本仓库 PQ 文件的 metadata 里没有 X25519 stanza。
- 派生：`ssh-to-age`，来自 host key 与 personal key。
- zen14 的 `~/.config/sops/age/keys.txt` 里仍保留旧 X25519 身份，方便手工 `sops` 解 `nix-secrets`；这不影响 PQ 文件的安全性（文件里没有对应 stanza）。
- nova13 的旧身份在 `~/.ssh/id_ed25519`，由 `sops.age.sshKeyPaths` 加载。

## 3. 各体系怎么解

### 3.1 NixOS 级 sops

`modules/nixos/sops/default.nix`：

```nix
sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
sops.age.keyFile = "/var/lib/sops-nix/pq-key.txt";
```

- `sshKeyPaths` 只用于 `nix-secrets` 的旧 X25519 文件。
- `keyFile` 用于本仓库 PQ 文件。

nova13 在 `systems/x86_64-linux/nova13/default.nix` 覆盖：

```nix
sops.age.keyFile = lib.mkForce "/home/jojo/.config/sops/age/keys.txt";
```

因为 nova13 的 NixOS/home sops 统一用 jojo 用户 key，没有 host/user 分家。

手工确认某个值（会输出明文，注意环境）：

```bash
# 本仓库 PQ 文件（clan vars；binary 模式，输出丢弃）
sudo SOPS_AGE_KEY_FILE=/var/lib/sops-nix/pq-key.txt \
  sops -d vars/per-machine/zen14/aliyun-work/access-key-id/secret >/dev/null

# 旧 nix-secrets 文件（仍 X25519，用 SSH key）
SOPS_AGE_SSH_PRIVATE_KEY_FILE=~/.ssh/id_ed25519 \
  sops -d --extract '["easytier/ali/network_secret"]' \
  ~/codeWorkspace/nix-secrets/secrets/env.yaml
```

### 3.2 home 级 sops

`modules/home/sops/default.nix`：

```nix
sops.age.sshKeyPaths = [ "/home/<user>/.ssh/id_ed25519" ];
sops.age.keyFile = "/home/<user>/.config/sops/age/keys.txt";
```

home 的 PQ secret 用 `keyFile`；`nix-secrets` 旧文件用 SSH key。

### 3.3 clan vars

`clan/zen14.nix` 的 generator 对应 `vars/per-machine/zen14/<generator>/<file>/secret`。当前 recipients 是 3 个 PQ key：

1. zen14 host PQ
2. jojo@zen14 PQ
3. jojo@nova13 PQ

```bash
# 读某个变量（会输出明文）
nix run .#clan -- vars get zen14 deepseek-api-key/api-key

# 换值
nix run .#clan -- vars set zen14 cloudflare-r2/access-key-id

# 按 sops/**/key.json 重加密（只改 recipient 包裹，不换 data key）
nix run .#clan -- vars fix zen14
```

`vars set` 会自动 git commit（`vars: update xxx for machine zen14`）。换 data key 要单独 `sops rotate -i <file>`。

### 3.4 私有 nix-secrets 仓（仍 X25519）

`secrets/env.yaml` 等仍用 SSH 派生 key；sops-nix 的 `sshKeyPaths` 会加载。手工解：

```bash
SOPS_AGE_SSH_PRIVATE_KEY_FILE=~/.ssh/id_ed25519 \
  sops -d --extract '["easytier/ali/network_secret"]' \
  ~/codeWorkspace/nix-secrets/secrets/env.yaml
```

### 3.5 nix-secrets 通用文件（agenix）

`secrets.nix` 的 `publicKeys` 定义 SSH 公钥，任意一把私钥都能解；仍走 X25519。

```bash
# agenix 的 .age 文件是 age 格式，不是 sops 格式
age -d -i ~/.ssh/id_ed25519 -o /tmp/out \
  ~/codeWorkspace/nix-secrets/<file>.age
```

### 3.6 GPG 私钥的双层 age 加密

`zrubing-primary-key.priv.age.age` 和 `zrubing-gpg-subkeys.priv.age.age` 是**双层 age**：

| 层 | 加密方式 | 解密需要 |
|---|---|---|
| 内层 `.priv.age` | `age -p`（scrypt + ChaCha20-Poly1305） | 你设的 **age passphrase** |
| 外层 `.priv.age.age` | agenix/age，SSH 公钥 | `~/.ssh/id_ed25519` |

解密（第一层用 key，第二层交互输入 passphrase）：

```bash
cd ~/codeWorkspace/nix-secrets

# 第一层：SSH key
age -d -i ~/.ssh/id_ed25519 -o /tmp/step1 \
  zrubing-primary-key.priv.age.age

# 第二层：passphrase（会提示输入，不回显）
age -d -o /tmp/primary.asc /tmp/step1

gpg --import /tmp/primary.asc
shred -u /tmp/step1 /tmp/primary.asc
```

## 4. 必须记住的凭据

| 凭据 | 作用 | 丢失后果 |
|---|---|---|
| `pq-keys-backup` 的 age passphrase | 解 PQ key 归档 | 若三台机的 key 也没了，PQ 文件不可恢复 |
| `keys-backup` 的 age passphrase | 解 SSH 根 key 归档 | SSH/agenix 根 key 无法恢复 |
| GPG 主密钥 passphrase | 使用 GPG（含 pass） | pass 全库作废 |
| LUKS passphrase | 开机解密系统盘 | 系统盘数据不可读 |
| SSH key passphrase | 使用 `~/.ssh/id_ed25519` 等 | 需重新生成并 rekey |

这些密码**不能存在任何机器上**，只能靠记忆或离线纸质备份。

## 5. 灾难恢复

### 5.1 场景 A：某台机器的 PQ key 丢失

影响：该机的 NixOS/home sops 解不开 PQ 文件；另一台机仍能解。

```bash
# 从归档恢复对应 key 到原路径，例如：
age -d <path>/pq-keys-backup.tar.gz.age | tar xzf -
sudo install -d -m 700 /var/lib/sops-nix
sudo install -m 600 zen14-host-pq.key /var/lib/sops-nix/pq-key.txt
# jojo keyring
install -d -m 700 ~/.config/sops/age
install -m 600 jojo-zen14-keys.txt ~/.config/sops/age/keys.txt
```

恢复后 `nixos-rebuild switch` / `home-manager switch` 重新激活。

如果 key 确实丢了：在另一台机生成新 PQ key，把公钥加入 `.sops.yaml` 与 `sops/**/key.json`，在另一台机能解密的机器上跑 `sops updatekeys` / `clan vars fix`，再 `sops rotate -i` 换 data key。

### 5.2 场景 B：jojo 个人 PQ key 丢失

影响：zen14 的 home sops、clan CLI 解不开；nova13 的 jojo key 或 zen14 host PQ 仍能解部分文件。

```bash
# 在 nova13 上解出需要的值，或从 pq-keys-backup 恢复 jojo key
nix run .#clan -- vars get zen14 cloudflare-api-token/token
```

恢复后重跑 `home-manager switch`。

### 5.3 场景 C：整机重装

1. 装系统。
2. **先从归档恢复 PQ key**：`/var/lib/sops-nix/pq-key.txt`、`~/.config/sops/age/keys.txt`。
3. 再 `nixos-rebuild switch`；`sops.age.keyFile` 必须在 activation 前存在。
4. **不要用 `sops.age.generateKey`**：它只调用 `age-keygen`，生成的是 X25519，不是 PQ。

```nix
# 错误做法：sops.age.generateKey = true;
# 正确：手工恢复 keyFile
sops.age.keyFile = "/var/lib/sops-nix/pq-key.txt";
```

### 5.4 场景 D：pass 解不开

1. 先确认 GPG 私钥在不在：`gpg --list-secret-keys`。
2. 不在就从 `zrubing-gpg-subkeys.priv.age.age` 按 3.6 解出来导入。
3. 主密钥是 `sec#`（离线），只有 subkey 在本地 —— 解密 pass 只需要 subkey。

### 5.5 场景 E：PQ key 和归档全丢

若三台机器的 PQ key 和两份 `pq-keys-backup` 全部丢失，PQ 文件不可恢复。这是与旧 SSH 方案同级的单点；`pq-keys-backup` 的口令必须独立保存。

## 6. 根密钥备份

两套归档，都是 `age -p`（scrypt + ChaCha20-Poly1305，对称加密，不受量子威胁；前提是口令够强）：

| 归档 | 内容 | 用途 |
|---|---|---|
| `keys-backup.tar.gz.age` | `id_ed25519`、host key、`.pub`、README | SSH 根 key（旧） |
| `pq-keys-backup.tar.gz.age` | `zen14-host-pq.key`、`jojo-zen14-keys.txt`、`jojo-nova13-keys.txt`、`PUBKEYS.txt`、README | PQ key（新） |

每个归档两份（R2 异地 + U 盘离线），打包时本机 `/tmp` 临时一份：

| 副本 | 位置 | 用途 |
|---|---|---|
| 1 | `r2:<bucket>/keys/zen14/keys-backup.tar.gz.age` | SSH 归档，异地 |
| 2 | `r2:<bucket>/keys/zen14/pq-keys-backup.tar.gz.age` | PQ 归档，异地 |
| 3 | U 盘同名两份 | 随身/离线 |
| 4 | 本机 `/tmp`（临时） | 打包源，用完即删 |

恢复方式：

```bash
age -d pq-keys-backup.tar.gz.age | tar xzf -
cat PUBKEYS.txt   # 只含公钥，恢复后对照
```

**必须记住的**：两个归档的 age passphrase。它们与 GPG passphrase、LUKS passphrase 相互独立，**不要和归档存在一起**。

## 7. 迁移收尾：行动项与残余风险

> 只放两类东西：**必须有人做、不做会腐烂的一次性动作**（7.1），和**做不完、只能定期复核的残余风险**（7.2）。
> 能写成代码约束的不进这两类——它们在 7.3 挂号，由机制而不是记忆保证。

### 7.1 行动项（做完打勾，勾完删行）

- [ ] **轮换真实凭据。** cutover 只保护新写入；`git log` 里的旧 X25519 密文仍能解出同一批值，值不换等于没迁。
  - 范围：`vars/per-machine/zen14/**` 里所有凭据类值（access key、API token、JWT secret、密码）。
  - 不换：URL、bucket 名、endpoint、region 这类非凭据。
  - 验收：每个 generator 的新值产生时间晚于 cutover 提交，且旧密文解出的值不再能登录任何在线服务。
- [ ] **删除 cutover 前的旧 key 备份。** `~/.config/sops/age/keys.txt.pre-pq-*` 是旧 X25519 身份，留着等于给 `git log` 里的旧密文配了一把钥匙。确认新流程可解后立即删除。
- [ ] **迁移根密钥**（按顺序，每步单独验收）：
  1. 私有 `nix-secrets` 仓的 `secrets/env.yaml`——含跨机共享的 `network_secret` 与第三方 key，寿命以年计，是当前最大的暴露面。
  2. agenix 的 `*.age`——外层仍是 SSH 派生 X25519。
  3. SSH host key 与 personal key——上面两者的信任根，最后迁，代价最高。
  - 验收：每步完成后，对应仓库的 metadata 里不再有 `age1` X25519 stanza。

### 7.2 残余风险（做不完，只复核）

| 风险 | 为什么消不掉 | 复核节奏 |
|---|---|---|
| `pq-keys-backup` 的口令是单点 | 口令只能靠记忆或离线纸质；存在任何机器上都会削弱它 | 每次演练时确认还能想起 |
| `age-keygen -pq` 实现年轻（2025-11 引入） | hybrid 防的是密码分析，不是实现 bug；兜底只有归档和 git 历史里的旧密文 | 每次升级 sops / age 时扫一眼上游 issue |
| 归档从未验证过能否恢复 | 只有演练能证明，读代码证明不了 | 每半年：拉回归档 → 解密 → `age-keygen -y` 对照 `PUBKEYS.txt` |
| 私有仓与 agenix 仍 X25519 | 迁移进行中 | 随 7.1 第三项推进自动消失 |

### 7.3 结构性修复（挂代码，不占人工待办）

> 这三条**不进待办**：待办会腐烂，约束不会。落点写在这里，是为了让它们在代码里缺席时能被发现。

1. **`vars/**` 没有 creation rule。** `sops -e` / `sops updatekeys` 直接报 `no matching creation rules found`；收件人事实上有两个真源（`.sops.yaml` 管 `systems/**`，`sops/**/key.json` 管 `vars/**`），漂移是静默的。
   - 落点：`.sops.yaml` 增 `^vars/` 规则，或 `scripts/check-sops-recipients.sh` 做集合比对。
   - 现状：未落地。
2. **sops 版本下限。** `age1pq1` 只有 sops ≥ 3.13 认；nixpkgs 一退版，崩在开机激活路径上，是最坏的失败模式。
   - 落点：`flake.nix` 断言 + CI 一条“用测试 key 解 PQ 样本”的 smoke test。
   - 现状：未落地。
3. **nova13 的 system secrets 依赖 `/home/jojo`。** system 级激活与 home 挂载时序耦合；`/home` 若是单独加密卷，开机会卡住。
   - 落点：host PQ key 放 `/var/lib/sops-nix/`，与 zen14 对齐。
   - 现状：未落地。

## 8. 相关文件

| 文件 | 作用 |
|---|---|
| `modules/nixos/sops/default.nix` | NixOS 级 sops key 与 secrets 声明 |
| `modules/home/sops/default.nix` | home 级 sops key 与模板 |
| `clan/zen14.nix` | clan vars generator 定义 |
| `.sops.yaml` | `systems/**` 的 PQ recipients（**无 `vars/` 规则**，见 7.3） |
| `sops/machines/zen14/key.json` | zen14 host PQ 公钥 |
| `sops/users/jojo/key.json` | jojo@zen14 / jojo@nova13 PQ 公钥 |
| `~/codeWorkspace/nix-secrets/secrets.nix` | agenix 的 recipients 映射（仍 X25519） |
