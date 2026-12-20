# 无 TLS 的 MTProxy（telemt）构建与部署

## 结论回顾：为什么是 telemt

| 实现 | 能否做到「完全不含 TLS」 | 静态单文件 |
|---|---|---|
| **mtg v2** | **不能**。`mtglib/secret.go` 硬性要求 secret 首字节 `0xee` 且必须带域名，否则报错；legacy 无前缀 secret 和 `dd` 已被作者删除 | 能 |
| **telemt** | **能**。`[general.modes] tls = false` + `classic = true` | 能（Rust musl target） |
| 官方 C 版 MTProxy | 能（`-S <hex>` 默认无 fake TLS） | 麻烦，要自己搞静态 `libssl.a`/`libz.a` |

mtg 的源码证据：

```go
if decoded[0] != secretFakeTLSFirstByte {
    return fmt.Errorf("incorrect first byte of secret: %#x", decoded[0])
}
...
if s.Host == "" { return fmt.Errorf("hostname cannot be empty: %s", text) }
```

## 构建

在 Debian 编译机上：

```bash
sudo bash build-telemt.sh                # 跟默认分支
REF=v3.5.17 sudo bash build-telemt.sh    # 或锁定 release tag，便于复现
```

产物在 `/opt/telemt-build/artifacts/telemt-<版本>-x86_64-linux-musl-static`，脚本会自动用 `file` / `ldd` / `readelf -d` 验证它确实没有 `NEEDED` 动态依赖，并生成 `.sha256`。验证不通过脚本会直接失败退出，不会把半成品交给你。

编译目标 `x86_64-unknown-linux-musl` 默认 `crt-static`，产物不依赖 glibc / musl libc / 任何 `.so`，扔 Ubuntu、CentOS、Alpine 都能直接跑。

**注意**：telemt 的 `Cargo.toml` 里 `lto = "fat"` + `codegen-units = 1`，在 ≤1GB 内存的机器上容易 OOM。脚本会在这种情况下自动降级成 `lto=thin` 重试，功能一致，只是体积略大。

## 部署到 VPS

推荐用引导式安装器 `install-telemt.sh`（可自定义端口/模式/secret/限速等，失败自动回滚）。想要只传一个文件，就用打包好自带二进制的 `dist/install-telemt-bundled.sh`：

```bash
# 单文件：scp 过去就能装（默认 8443 + secure-only + 无 TLS）
scp dist/install-telemt-bundled.sh user@VPS:~/
ssh user@VPS
sudo bash install-telemt-bundled.sh              # 一路回车
sudo bash install-telemt-bundled.sh --yes --port 9443 --public-host proxy.example.com   # 或非交互
```

不带二进制时用 `install-telemt.sh`，把它和二进制放同一目录即可（或 `--binary` 指定路径）。细节与参数见下文「引导式安装器」。

`deploy-telemt.sh` 保留作为对已有实例重部署的窄路径（会检查静态性、建用户、生成 secret、装 systemd、做 TLS 反验）：

```bash
# 把三个文件放同一目录
scp telemt-*-x86_64-linux-musl-static telemt.toml telemt.service deploy-telemt.sh user@VPS:~/
ssh user@VPS
sudo bash deploy-telemt.sh ./telemt-*-x86_64-linux-musl-static
```

手动流程等价如下：

```bash
# 1. 传二进制
install -m 0755 telemt-*-x86_64-linux-musl-static /usr/local/bin/telemt

# 2. 建用户和数据目录
useradd --system --home-dir /var/lib/telemt --shell /usr/sbin/nologin telemt
mkdir -p /etc/telemt /var/lib/telemt

# 3. 配置 + 生成 secret
cp telemt.toml /etc/telemt/telemt.toml
od -An -tx1 -N16 /dev/urandom | tr -d ' \n'   # 输出 32 位 hex，填进 [access.users]
chmod 640 /etc/telemt/telemt.toml && chgrp telemt /etc/telemt/telemt.toml

# 4. 起服务
cp telemt.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now telemt
systemctl status telemt

# 5. 放行端口（注意是 8443，不是 443）
ufw allow 8443/tcp
```

## 实际构建结果（已验证）

在 Debian 13 trixie / rustc 1.100.1 上构建，`lto=fat` 用时 4m37s：

| 项 | 值 |
|---|---|
| 版本 | telemt 3.5.17（commit `dac7aee`，`3.5.17-15-gdac7aee`） |
| SHA256 | `dc2516f105001b6e0b967e506c70356ecebba6ee9eb688b5342be80d3aeee60d` |
| 大小 | 20.02 MB（已 strip） |
| ELF 头 | `7F 45 4C 46 02 01 01`，`e_type=03`(PIE)，`e_machine=3E 00`(x86-64) |

静态性三重验证：

```
file          →  static-pie linked, stripped
ldd           →  statically linked
readelf -l    →  PT_INTERP 段数量 = 0     ← 连动态加载器都不需要
readelf -d    →  有 Dynamic section，但 0 个 NEEDED
```

最后一条要注意：static-pie 会有一个 Dynamic section（自重定位表 RELA/INIT），**它不是动态依赖**。判断静态与否要看有没有 `NEEDED` 条目，这里是 0 个。

### 「确实没有 TLS」的双向证据

正向（服务端自己的判断）：

```
telemt::proxy::client::running_lifecycle: Handshake type detected  is_tls=false
telemt::proxy::handshake::mtproto:        MTProto handshake: no matching user found
```

反向（外部探测）：

```bash
echo Q | openssl s_client -connect 127.0.0.1:8443
# → error:0A000126:SSL routines::unexpected eof while reading
```

握手做不出来，端口上不存在 TLS 服务。

### 已验证 / 未验证

已验证：静态性、进程能起来并监听、`tls = false` 生效、控制 API 与 `healthcheck --mode ready` 返回 ok、出网可达 Telegram DC（149.154.167.51 / 149.154.175.53 的 443 均通）、Middle-End pool 能拉到 `proxy-secret`（len=128, key_sig `0xcafaf9c4`）并开始初始化 12 台 ME。

**未验证：真实 Telegram 客户端跑通完整会话。** 这一步只能拿手机客户端连一次，看日志里是否出现成功的 MTProto 握手与转发流量。

### 一个正常的启动瞬时现象

首次启动会先报一条 ERROR，然后自己恢复：

```
ERROR ME startup failed: proxy-secret is unavailable and no saved secret found; falling back to direct mode
...
 INFO Downloaded proxy-secret OK len=128
 INFO ME pool initialization continues in background; startup continues with conditional Direct fallback
```

因为 `proxy-secret` 要第一次运行时才从 Telegram 下载并缓存，之前会临时退回 Direct 直连模式。**不是故障**，第二次启动就不会再出现。



## 客户端接入

设 secret 为 `cafe...babe`（32 位 hex），VPS 地址 `1.2.3.4`，端口 `8443`：

| 模式 | secret 写法 | 说明 |
|---|---|---|
| Classic | `cafe...babe` | 纯 MTProto 混淆，开头无任何假 TLS 字节 |
| Secure（推荐） | `dd` + `cafe...babe` | 同样无 TLS，但加随机包长填充，更抗包长特征识别 |

```
tg://proxy?server=1.2.3.4&port=8443&secret=ddcafe...babe
https://t.me/proxy?server=1.2.3.4&port=8443&secret=ddcafe...babe
```

Telegram 客户端里：设置 → 代理 → 添加代理，填服务器 / 端口 / 密钥。

## 两个实践要点

1. **别监听 443。** 不做 fake TLS 却在 443 上跑非 TLS 的高熵流量，本身就是 DPI 眼里的强异常信号。用 8443 这类非标准端口，只依赖载荷层混淆。
2. **优先用 `dd`（Secure）而不是纯 Classic。** 官方 MTProxy 的 README 就提到「某些 ISP 靠包长识别 MTProxy」，随机填充正是针对这个的；而 `dd` 模式不含任何 TLS，符合你的要求。

## 控制 API

只绑回环，别暴露公网：

```bash
curl -s http://127.0.0.1:9091/v1/health
telemt healthcheck --mode ready /etc/telemt/telemt.toml
```

改完配置热加载：

```bash
telemt reload /etc/telemt/telemt.toml
```

## 内网测试机实测记录

环境：Debian 13 / x86_64 / **1 vCPU / 965MB** / 磁盘 4.8G，地址是内网 `203.0.113.10`。静态二进制直接跑起来，无需任何运行库。

部署后状态：

```
Transport: Direct DC - TCP - standard DC-over-TCP
Listening on TCP endpoint addr=0.0.0.0:8443 transport=Mtproxy
NRestarts=0    RSS = 30.6 MB    60s 内 WARN/ERROR = 1 条
```

唯一那条 WARN 是 `Classic mode is vulnerable to DPI detection; enable only for legacy clients` —— 属于提示不是故障，正是"无 TLS"这个选择的固有代价。`openssl s_client` 打 8443 依旧握手被拒。

### 实测暴露并修掉的四个问题

| 症状 | 根因 | 处理 |
|---|---|---|
| `file: command not found` 直接退出 | 脚本顶部 `set -euo pipefail` 把展示性命令变成致命错误，精简系统常无 `file` | `file` 改可选，静态性判断交给 `readelf`，再用 ELF 魔数兜底 |
| 打印出的 secret 是全零 `0000...` | 提取用了无锚定的 `grep -Eo '[0-9a-f]{32}'`，先抓到配置注释里的示例占位 | 提取改为锚定行首 `^[key] = "[0-9a-f]{32}"`，与守卫逻辑一致 |
| `Failed to ... : Read-only file system` | `ProtectSystem=strict` 把 `/` 挂只读，进程没地方写 `telemt.limit.json` / 快照 | unit 加 `WorkingDirectory=/var/lib/telemt`（该目录已 `chown telemt`） |
| 12 台 ME 全 `alive=0`，每 900s 刷一轮 WARN | 出站到 `149.154.175.100:8888` **被静默丢弃（超时不是拒绝）**，同机 443 全通 | 部署脚本先探 8888，不通就自动置 `use_middle_proxy = false` 走直连 |

### 一个假阳性陷阱（值得记住）

部署脚本第 5 步用 `openssl s_client` 握手失败来证明"没有 TLS"，但**进程没起来时端口连接被拒，握手同样失败** —— 这项检查会变成摆设。所以现在先轮询等到 `ss -ltn` 出现 `:8443`，再确认 TCP 能建立，之后握手失败才是"协议层无 TLS"的证据。

同理，验证目录可写不能用 root 的 `test -w`（永远为真），要 `su -s /bin/bash telemt -c 'touch ...'` 真正降权试写。

### 链接里的地址

`deploy-telemt.sh` 用 `ifconfig.me` 生成链接，内网机器上那会是个错的公网地址。测试机已把 `public_host = "203.0.113.10"` 写进 `[general.links]`，日志里的链接就正确了。正式上线按实际可达地址填 `public_host`（或域名）。

## 端到端已验证（真实客户端）

手机客户端经 `203.0.113.20` 连入 `203.0.113.10:8443`，实测证据：

```
API  /v1/users        current_connections=4   active_unique_ips=1 ["203.0.113.20"]
API  /v1/stats/upstreams  connect_attempt=7  connect_success=7  connect_fail=0
                          healthy_total=1/1  route_kind=direct  dc 1-5 全部有延迟样本
```

转发正确性用 `ss -ti` 的 tcp_info 字节计数做 15 秒差值，客户端侧与 DC 侧**逐连接精确配对**：

```
客户端 50581 上行   368  →  DC 149.154.171.5  发出   368   相等
DC    149.154.171.5 收  2159  →  客户端 50581 发出  2159   相等
客户端 50582 上行   796  →  DC 149.154.175.50  发出   796   相等
DC    149.154.175.50 收  2410  →  客户端 50582 发出  2410   相等
客户端 50594 上行  2698  →  DC 149.154.167.91  发出  2698   相等
DC    149.154.167.91 收 63077  →  客户端 50594 发出 63077   相等
```

15 秒合计：上行 5038 = 5038（逐字节相等），下行 DC 侧 76,986 vs 客户端侧 77,714，差 728 字节（0.94%）来自采样边界上代理内部缓冲区的存量排出。

同期 `openssl s_client` 打 8443 仍握手被拒 —— 即：**真实会话在跑，且这个端口上没有 TLS**。

### 测量方法上的两个坑（都是我自己踩过的）

`ss` 的过滤器左括号后**必须有空格**：`'( sport = :8443 )'` 可以，`'(sport = :8443)'` 解析失败。加上当时顺手写了 `2>/dev/null`，"过滤器语法错误"就被吞成了"零条连接"的假结论。调试期保留 stderr。

`ss -tn` 的第 2/3 列是 Recv-Q/Send-Q（正常空闲时恒为 0），**不是字节数**。要量流量得用 `ss -ti` 续行里的 `bytes_sent` / `bytes_received`。另外这台精简系统没有 python3，解析 JSON 只能靠 `tr`/`sed`。

## 最终生效配置：只留 Secure

`[general.modes]` 改成 `classic = false` / `secure = true` / `tls = false` 之后，服务端自证的三处：

```
启动横幅   Modes: classic=false secure=true tls=false
握手日志   MTProto handshake successful peer=203.0.113.20:50627 user=me dc=5 proto=Secure tls=false
链接横幅   MAESTRO: DD: tg://proxy?server=203.0.113.10&port=8443&secret=dd...      ← 只打 DD 一条
```

原先那条 `WARN Classic mode is vulnerable to DPI detection` 随之消失，本进程 WARN/ERROR 归 0。客户端如果本来用的就是带 `dd` 前缀的链接，**切换后无需任何改动**，重启服务时会自动重连（实测 3~4 条连接秒级恢复）。

## 这台机器的出网实况：抖动，不是稳定封锁

这一段的前后结论改过三次，把过程留在这里，避免以后又被单点样本带偏。

第一次：测 `149.154.175.100:8888` 超时 → 归因"8888 被丢弃"。
第二次：补测发现 `149.154.175.100:443` 也超时、而其余 DC 的 8888 全超时 → 改口"8888 端口级封锁 + DC3 额外按 IP 过滤"。
第三次：几分钟后同一批目标**发生翻转**，前两个结论都不成立：

| 时刻 | DC1 `175.50` | DC2 `171.5` | DC4 `167.91` | DC3 `175.100` |
|---|---|---|---|---|
| 06:21 启动报告 | 1 ms | 1 ms | 1 ms | **FAIL** |
| 06:26 补测 | 超时 | 超时 | 超时 | **7 ms OK** |
| 06:29–06:30 | OK | OK | OK | OK |

同时刻对照组一直 7-8ms 正常：Cloudflare / Google / GitHub 的 443、出口 HTTPS 200、DNS 解析正常；本机也没有资源问题（`TIME_WAIT=4`、`SYN-SENT=0`、conntrack 未加载、telemt fd=14、内存 19MB）。失败形态是纯超时（连 RST 都没有），可达时一律 7-8ms。

**最终判定：这台内网测试机的出站到 Telegram 是间歇抖动的，不是任何稳定策略。** 结论只能下到这一步 —— 单次或单目标观测都不足以刻画它。真实公网 VPS 上重测才有意义。

### 抖动期间与自愈过程（代理侧表现）

```
06:24–06:28  DC 连接超时 → WARN: Upstream marked unhealthy / Connection closed with error
             API: ready:false  reason:"no_healthy_upstreams"  healthy_upstreams:0/1
             期间客户端持续重试，握手能过但转发失败（累计 18 次 Connection closed with error）
06:28:58     五个目标全部恢复 → ready:true，客户端自动重连 3 条
06:29:43–06:30:40  连续 8 轮全 OK，WARN 计数冻结在 103（零新增），转发双向逐字节相等
```

**没有对服务端做任何干预，路径恢复后代理与客户端都自行恢复正常。** 也就是说这种抖动下代理的行为是正确退避 + 自愈，不是卡死；`no_healthy_upstreams` 期间 `admission_open` 仍为 `true`，只是会话建不起来。

### 排查手法（可复用）

判定"是代理坏了还是网络坏了"，要同时测三类目标再下结论：目标服务（各 DC IP:443）、对照组（`1.1.1.1` / `8.8.8.8` / GitHub 的 443）、本机资源（`TIME_WAIT` / `SYN-SENT` / conntrack / fd）。只测目标服务就把锅甩给程序，是我这几轮实际犯过的错。脚本见 `diag-egress.sh`、`flap-monitor.sh`。

`deploy-telemt.sh` 的 middle-end 探测遍历 4 个候选地址，任一 8888 可达才保留 ME —— 但注意它同样只是单次观测，在抖动机房可能误判，必要时手工核对 `journalctl` 里的启动连通性报告。

影响：ME 池完全不可用（middle-end 就用这些地址），代理只能跑 Direct；客户端若被分配到 DC3 会连不上。换机房前值得先看这份报告。

## 脚本行为修正汇总

`deploy-telemt.sh` 经实测驱动的六处修正：

1. `file` 从硬依赖改为可选，静态性判断交给 `readelf -d` 查 `NEEDED`，再用 ELF 魔数兜底
2. 提取 secret 锚定行首，不再抓注释里的 `0000...` 占位；并校验裸键落在 `[access.users]` 表下
3. 先轮询等到端口 `LISTENING` 且 TCP 可连，再做 TLS 反验，避免"连接被拒"被当成"没有 TLS"的假阳性
4. 先探 middle-end 可达性，不通则自动 `use_middle_proxy = false`，避免每 900s 重试刷屏
5. 接入链接**只打印实际启用的模式**（`classic=false` 时不再打出一条连不上的 Classic 链接）
6. 地址优先取配置里的 `public_host`，没有才回落到 `ifconfig.me`（内网机器上后者会打出连不通的地址）

`telemt.service` 加 `WorkingDirectory=/var/lib/telemt`，配合 `ProtectSystem=strict` 才有可写目录存放 quota 快照，否则每次退出都会报 `Read-only file system`。

## 使用限制（apply-limits.sh）

限制字段是 `[access]` 下的一组**并列 map，键为用户名**，不是 `[access.users]` 的内联字段 —— 写成 `me = { max_tcp_conns = 8 }` 那种形式不会生效（依据 `src/config/types/access.rs` 的 `AccessConfig`）。

```toml
[access.user_max_tcp_conns]     me = 8                    # 并发 TCP，Telegram 正常 2~4
[access.user_max_unique_ips]    me = 3                    # 同一 secret 的不同来源 IP 数
[access.user_data_quota]        me = 107374182400         # 100 GiB
[access.user_quota_periods]     me = "monthly"            # 只接受 daily|weekly|monthly
[access.user_rate_limits.me]    up_bps = 10000000         # 0 = 不限
                                down_bps = 50000000
```

两处会直接导致启动失败的硬约束，源码里核对过：

1. `user_quota_periods.<user>` 要求该用户存在**且** `user_data_quota.<user> > 0`，否则报 `access.user_quota_periods.x requires an existing user with a positive data quota`
2. `UserQuotaPeriod` 是 `#[serde(rename_all = "lowercase")]`，写 `"Monthly"` 会解析失败

`apply-limits.sh` 的做法：备份 → 记下原权限/属主 → 按标记行截断旧段落（幂等，实测连跑两次每张表仍只有 1 份）→ 追加 → **还原权限** → 重启，**90 秒内没进 LISTENING 就自动回滚备份并再次启动**。生效确认看 API 的 `limits.effective`：

```
max_tcp_conns=8  max_unique_ips=3  data_quota_bytes=107374182400  quota_period=monthly
rate_limit_up_bps=10000000  rate_limit_down_bps=50000000
limits.desired / limits.effective 均为 {"value":8,"origin":"user_override"}
```

`origin: user_override` 说明是用户级覆盖而非继承全局（全局 `user_max_*_global_each` 默认 0 = 不限）。改完客户端自动重连，`WARN/ERROR` 保持 0。

**没能验证的部分**：限制的实际拦截动作没测 —— 要触发 `max_unique_ips` 需要 4 个不同来源 IP，触发 `max_tcp_conns` 需要 8 个合法 MTProto 会话，内网测试机造不出这些条件。已验证到的程度是：配置被正确解析、值进入 `effective` 且来源标记正确、服务正常承载既有会话。

### 这个脚本自己制造过的安全事故（已修）

第一版用 `awk ... > $CONF.tmp && mv $CONF.tmp $CONF` 改配置。`mv` 是换 inode，新文件的 mode/group 是**默认值 0644 root:root**，于是部署时 `chmod 640 + chgrp telemt` 的收紧被静默抹掉，**含 secret 的配置变成同机任何账号可读**。服务仍然正常（644 谁都能读，所以反而更"稳"），因此这个回归完全没有表面症状 —— 是后来写安装器时对比权限才发现的。

正确姿势两条：

1. 改配置前先 `stat -Lc '%a'` / `'%u:%g'` 记下来，`mv` 之后 `chmod` + `chown` 还原
2. 目标形态是 `0640 root:telemt`：**0640 root:root 会让服务读不到自己的配置**（`Config error: Permission denied (os error 13)`，表现为 systemd 反复 1/FAILURE 重启），0644 则泄露 secret，两种错法都见过

测试机上已把主配置修回 `640 root:telemt`，四个 `.bak*` 备份收紧为 `600 root:telemt`，并用 `runuser -u nobody -- cat` 确认其他账号读不到、`runuser -u telemt -- head` 确认服务用户读得到。

## 引导式安装器 install-telemt.sh

一台干净机器上从零装到能用的完整脚本，取代 `deploy-telemt.sh`（后者仍保留，是对已有实例做重部署的窄路径）。

```bash
# 交互：一路回车，中括号里是默认值
sudo bash install-telemt.sh

# 非交互：预设值跳过提问
sudo bash install-telemt.sh --yes --port 9443 --mode secure \
     --public-host proxy.example.com --quota-gb 200 --max-ips 5
```

可自定义的项：`--port --listen --mode --user --secret --public-host --max-conns --max-ips --quota-gb --quota-period --up-mbps --down-mbps --no-limits --api-port --no-api --no-systemd --prefix --service --binary --dry-run --yes`。

`--mode` 三档都保持 `tls = false`：`secure` → `classic=false secure=true`；`classic` → `classic=true secure=false`；`secure+classic` → 两者都开。

### 单文件形态（自带二进制）

```bash
bash pack-install.sh install-telemt.sh telemt-3.5.17-x86_64-linux-musl-static install-telemt-bundled.sh
# 产物 28MB，只需这一个文件： scp 过去 → sudo bash install-telemt-bundled.sh
```

打包器三重自检：产物过 `bash -n`；解出的负载 SHA 必须等于原二进制；正文用 `cmp -n $(stat -c%s 源)` 按字节确认与源脚本一致。负载每行加 `# ` 前缀（纯注释），所以 bash 即便解析到也不会当命令执行，`bash -n` 才能整文件通过；正文在负载前显式 `exit 0`。

跨平台验证过：Linux 上 `awk|base64 -d` 与 Windows 上 PowerShell `[Convert]::FromBase64String` 解出的都是 `dc2516f1…`、20994128 字节。

### 实测抓到并修掉的 bug（每个都是真跑出来的）

| 症状 | 根因 |
|---|---|
| `--prefix` 隔离安装时 `install: cannot create ... No such file` | 只 `mkdir -p` 了配置和数据目录，漏了 `$BIN_DIR`；更糟的是 `echo "已安装"` 写在 `&&` 链外，安装失败也照打，等于撒谎 |
| 失败后 systemd 一直 203/EXEC 循环重启 | 回滚只 `restart`，没先 `stop`，也没在全新安装失败时 `disable` |
| `Permission denied (os error 13)` 起不来 | 配置 `0640 root:root`，服务用户读不到（见上一节） |
| 幂等重跑会变成 TOML 重复表 → 启动失败 | 段落标记写在段落**末尾**，"截到标记行"的清理只删掉标记留下段落 |
| 非 tty 下可能永久卡死 | `read` 遇 EOF 后若默认值本身不合法会 `continue` 再次 read 到 EOF，无限循环；现在 EOF + 默认值不合法直接报错退出并提示用哪个参数 |
| `--port 443` 会 EACCES | unit 把 `CapabilityBoundingSet` 清空了；现在端口 <1024 才条件性加 `CAP_NET_BIND_SERVICE` |
| 重复运行给自己改配置时把自己判成"端口被占用" | 预检加了归属判断：`ss -Htlnp` 里的 pid 等于自家 `MainPID` 就放行，并先 `stop` 再 `start`（否则旧监听会骗过就绪探测，回滚形同虚设） |
| 摘要打出 `no（并发 8 / IP 3 ...）` 自相矛盾 | `${WITH_LIMITS:+...}` 对恒非空的 `yes/no` 变量永远展开 |

就绪等待从 40s 提到 90s：实测冷启动到 `LISTENING` 就要 27s（telemt 启动会自己探一轮 DC），预算小了会把正常慢启动误判成失败。

已验证通过的路径：交互模式（喂 `abc` 会被正则拒绝并重问，最终端口是 18446）、非交互 `--yes`、`--dry-run`（不落盘、不装 unit）、`--help`、单文件自解压、同端口重配置（限速改动写进去且 API 回报 `rate_limit_down_bps:20000000`）、TLS 反验、失败回滚与清理。测试全程用隔离实例（`--prefix /opt/it* --service telemt-it* --port 1844x`），主实例 8443 未受影响，测完清理干净（`systemctl list-unit-files 'telemt*'` 只剩 `telemt.service`）。

### 重新编译的结果：产物逐字节不变

用户要求的"把修好的东西编进去"这一项，实测结论是**没有东西可编**：之前修的 secret 提取、静态性判断、`WorkingDirectory`、按模式打印链接、幂等标记全在 shell 脚本和 systemd unit 里，二进制行为一行未改。按当前 HEAD（`dac7aee` = `3.5.17-15`，上游无更新提交、最新 tag 仍是 `3.5.17`）删掉 target 全量重编，4m01s 后的产物 SHA256 仍是 `dc2516f105001b6e0b967e506c70356ecebba6ee9eb688b5342be80d3aeee60d`，与已部署的那份完全相同（顺带说明这个构建是可复现的）。`readelf -d` 无 `NEEDED`、`ldd` 报 statically linked、`static-pie linked`，实跑 `telemt 3.5.17`。

### 两个新增的判读教训

1. **`ready:true` 不等于 DC 可达。** 有一次 `/v1/health/ready` 报 `ready:true healthy_upstreams:1/1`，同一时刻原始 TCP 探测四个 DC 的 443 全部超时，而 `1.1.1.1:443` 正常。健康判定有缓存成分，可达性要自己按 `目标IP × 端口` 逐个探。
2. **Windows 侧改脚本文件要当心编码。** `Get-Content -Raw` 不指定编码会按本地码页解码 UTF-8，中文注释直接变乱码；`Set-Content -Encoding utf8` 又会加 BOM，导致远端 `bash` 把 shebang 读成 `\xef\xbb\xbf#!/usr/bin/env`。后果很隐蔽：脚本还能跑，但里面的中文 grep 永远空匹配，测试断言集体假通过。要么别用 PowerShell 重写这些文件，要么远端先 `sed -i '1s/^\xef\xbb\xbf//'`，并且**断言用 ASCII**。

## 整理成公开仓库这一轮：又抓出 5 个 bug

把脚本拆进仓库结构、把硬编码的路径/端口/服务名参数化之后，跑了一轮 70+ 项的针对性回归（隔离实例：`--prefix /opt/x4 --service telemt-x4 --port 1848x`，测完 `disable`+`userdel`+删目录，主实例与构建产物不受影响）。下面每条都是真跑出来的，不是 review 看出来的：

| 症状 | 根因 | 教训 |
|---|---|---|
| **全新机器装完起不来**：`Config error: Permission denied (os error 13)`，配置变成 `0640 root:root` | `chown "root:$RUN_USER" "$CONF" 2>/dev/null \|\| chown root "$CONF"` —— 服务账号要到"装二进制"那一步才创建，写配置时它还不存在；chown 失败被兜底静默吞掉 | 之前那轮"实测通过"是因为测试机上 `telemt` 账号早已存在，**首次安装这条路径从来没被测过**。`|| 一个看起来正常的降级` 会把错误悄悄变成症状；用户创建挪到写配置之前，chown 失败直接报错并回滚 |
| `deploy-telemt.sh` 完全不能用，报 `TOML 结构有问题` 后退出 | secret 用 `printf >> "$CONF"` 追加到文件**末尾**，而模板末尾是限制段表。脚本自己的守卫（"最后一个表头必须是 `[access.users]`"）检出并中止——守卫是对的，写法是错的 | 往 TOML 里写值要按表定位插入，"末尾这个表恰好对"不能当设计。改成 awk 定位 `[access.users]` 表头插入，并用表作用域的 awk 断言"里面正好 1 条 secret" |
| 换个用户名就起不来：`access.user_quota_periods.me requires an existing user with a positive data quota`，systemd 每 3 秒一轮重启 | 配置模板把限制段**预填成 `me`**，而 secret 是按 `USER_NAME=acct5` 写的，两边用户名不一致 | 模板里不要预填与身份绑定的值：改成整段注释 + 由 `apply-limits.sh` 按用户名生成。同时补了 `ops/check-config.sh`，在重启前就查出这类不一致，不用去 journalctl 里捞 |
| 安装器装好后接着跑 `apply-limits.sh` → 出现两份 `[access.user_data_quota]` → 拒绝启动 | 幂等标记只有 `apply-limits.sh` 会写，安装器写的限制段没有标记，"截到标记行为止"找不到段落，于是追加出第二份 | 多个脚本共写同一份文件，必须有**共享的归属约定**：同一条标记行，两边注释互指。另外 `apply-limits.sh` 改成先在管道里预览"截完之后还残留什么"，不通过就原样退出，绝不留下改了一半的配置 |
| `deploy-telemt.sh` 活都干完了却 exit 1；重跑时报 `SECRET_USER: unbound variable` | `set -euo pipefail` + `VAR=$(grep ... \| head -1)`：模板里 `public_host` 是注释掉的，grep 返回 1，`pipefail` 把非零传给赋值 → 脚本当场死；另一处变量只在 if 分支赋值，else 分支引用就撞 `set -u` | "没匹配到"在这些位置是**有默认值的正常分支**，不该被 `set -e` 当致命错误。这类取值统一走 `grab()`（`"$@" \|\| true`）；两个分支都要保证变量被赋值 |

顺带做的调整：

- 新增 `ops/check-config.sh`：重启前的配置体检，`FATAL`/`WARN` 两级。实测既能放过正常配置（且不误报），也能抓出幽灵用户、缺正配额、`tls = true`、配置 world 可读、重复表头这五类
- 新增 `--run-user`，并让服务账号默认等于服务名：多个实例共用一个系统账号时，`root:<账号> 0640` 挡不住实例之间互读 secret，那是假隔离
- `--help` 改成按注释块边界输出（原来 `sed -n '2,20p'` 会把 `set -uo pipefail` 和变量默认值一起打出来）
- 部署时复制模板用 `( umask 0177; cp ... )`，且先 `chgrp` 后 `chmod`：避免"即将含 secret 的配置"在 chmod 之前存在同机可读窗口
- `check-live.sh` 里内网客户端 IP 改成命令行参数；`diag-egress.sh`/`flap-monitor.sh` 里"已知被过滤"这类**只在那个机房成立**的断言改成中性描述，并补上"ready 有缓存成分"的提醒

### 一条被纠正的文档错误：限制生效的判据

之前写的是"生效确认看 `limits.effective`"。实测发现**限速和配额根本不在 `limits.effective` 里**，那里只有 `max_tcp_conns` 与 `max_unique_ips`：

```
"username":"acct6"
"max_tcp_conns":6
"data_quota_bytes":21474836480        ← 键名带 _bytes，不是 data_quota
"quota_period":"weekly"
"rate_limit_up_bps":5000000           ← 前缀是 rate_limit_，不是裸 up_bps
"rate_limit_down_bps":25000000
"limits":{"desired":{...},"effective":{"max_tcp_conns":{"value":6,"origin":"user_override"}, ...}}
```

按 `data_quota` 或 `down_bps` 去 grep，会得出"限制没生效"的假结论 —— 我自己就差点信了这个假结论，是断言的期望值恰好写成了正确键名才对不上的。**断言失败时先怀疑判据本身，再怀疑程序**：这一轮的 3 个"FAIL"里有两个属于此类（`grep -c` 数了 2 行而断言写死 1；服务日志里也打了一遍链接），只有第三个是脚本真坏了。

## 推到 GitHub 这一轮：5 个坑

发布本身也是一堆"看起来成功了"的假象，逐条记录（都当场修了）：

| 症状 | 根因 | 教训 |
|---|---|---|
| 仓库公开了，但 README 里的下载地址还是 `OWNER/...` 占位；本地却显示改写成功 | 提交写成 `git commit -qam --amend --no-edit --reset-author`：`-qam` 里的 `-m` 把后面的 `--amend` 当成提交信息吞了，于是 `--reset-author` 报 `fatal: --reset-author can be used only with -C, -c or --amend`，**整条提交失败**，README 的改写留在工作区；脚本没检查这条命令的返回值，继续 push 了上一个提交 | `-m` 永远单独写、后面紧跟真正的消息文本；提交完立刻断言两件事：`git status --porcelain` 为空，且 `git show HEAD:<关键文件>` 里目标内容真的存在。"命令跑了 + 后面步骤成功了"不等于这条命令成功 |
| 所有 JSON 取值全部返回空串，建仓后读不到 id，资产上传"成功"却无从判断 | `jget()` 写成 `python3 - "$key" <<'PY' ... PY`：heredoc 占掉了 stdin，`json.load(sys.stdin)` 解析的是**脚本自己的源码**，异常分支返回空串 | 用 heredoc 传脚本就不能再用 stdin 传数据。要么脚本走 `-c`（stdin 留给数据），要么数据走文件参数。写工具函数时先单测一条"取不到 vs 取到"，别让静默空值骗过后续判断 |
| `GET /user` 返回 404，一度以为 token 无效 | 只有 `repo` scope 的 classic token 读不到用户资料类端点，GitHub 对越权的私有数据统一返 **404**（不是 403/401）。`GET /user/emails` 同理 | 判断 token 是否被识别，看 `x-ratelimit-limit`（未认证 60 / 个人 token 5000）和 `x-oauth-scopes`，再用一个故意改坏的 token 做对照（它在别处返 401）。登录名可以从 `/user/repos` 的 `owner.login` 推，不必依赖 `/user` |
| 仓库 license 显示 `NOASSERTION`，明明放的是 MIT | `LICENSE` 在 MIT 正文中间插了一段中文许可范围限定。Licensee 做的是**全文匹配**，正文多一段就不认 | 要 GitHub 正确识别许可类型，`LICENSE` 就得是逐字标准文本；范围限定（"MIT 只覆盖本项目脚本，不含上游程序"）写进 README 的许可章节 |
| 推送后立刻复验，读到旧内容：README 还是旧长度、license 还是 NOASSERTION、topics 只有一个 | GitHub 多个读路径有缓存/异步：`raw.githubusercontent.com` 有 CDN TTL，`/repos` 的 `license`、`topics` 由后台重算 | 权威判据只有三种：`git ls-remote`（协议层无缓存）、按**完整 SHA** 取 commit 对象（对象不可变）、`contents/<path>?ref=<sha>`。复验失败先分清是"没生效"还是"读到缓存" |

顺带两条发布细节：

- 上传 Release 资产要打到 `uploads.github.com`，不是 `api.github.com`；用 `curl --netrc-file` 时两个 `machine` 都要写，漏了就是静默 401
- Release 正文里如果写了 SHA256，必须由 `sha256sum` 现场生成再拼进文件，不要手抄；发布后从 `releases/download/<tag>/<file>` 真下载一次，与源文件比对哈希（只看 API 报的 size 不能证明内容正确）

### 发布后的复验清单（可复用）

```bash
git ls-remote https://github.com/OWNER/REPO.git refs/heads/main   # 与本地 HEAD 一致
curl -s https://api.github.com/OWNER/REPO/commits/<完整SHA>        # 200 即对象已存在
curl -s "https://api.github.com/OWNER/REPO/contents/README.md?ref=<完整SHA>"   # 内容按 ref 取，无缓存
curl -sL https://github.com/OWNER/REPO/releases/download/<tag>/SHA256SUMS.txt | sha256sum -c -
```

## 一行安装与任意端口这一轮：4 个坑（v1.0.1）

发布之后用户提了两点：「不还是一步一步？我要一键」「端口是不是被固定成 8443 了」。第二点是误读 —— 端口一直是参数（`--port`、`--api-port`），交互式还会问；但快速开始写成了 `wget` + `sudo bash` 两条命令，默认值又处处显示 8443，读起来就像固定值。**文档呈现方式造成的误解也是 bug**，光回答"你没用对"没有意义。

### 坑 1：`curl | bash` 那 28MB 没法校验

一行安装最诱人的写法是 `curl -fsSL <单文件安装器> | sudo bash`，但单文件安装器把二进制 base64 附在自己尾部 —— 管道执行时脚本不作为文件存在，尾部负载**无从校验**。所以新增一层 `install.sh`（Release 资产同名）：下到临时目录 → 用同 Release 的 `SHA256SUMS.txt` 比对 → 交给安装器。

这层要写对几个细节，每个都是踩出来的：

- **stdin 要接回 `/dev/tty`**。`curl | bash` 时 stdin 是管道，安装器的 `read` 立刻 EOF。判据是 `[ -e /dev/tty ] && ( : </dev/tty )`，能开就把安装器 stdin 接到它，引导式提问照常；真没终端才自动加 `--yes`。
- **`set -e` 下取不到退出码**。`bash installer; rc=$?` 在安装器非零退出时脚本已经死了，`rc` 永远拿不到值，必须写 `bash installer || rc=$?`。
- **不能用 `exec bash ...`**。`exec` 会替换进程，EXIT trap 不触发，28MB 临时文件留在 `/tmp`。改成普通调用 + `cleanup`。
- **`--help` 不该先下载 28MB**。在引导器里短路掉。
- **`/tmp` 可能放不下**。小机器上 `/tmp` 是几百 MB 的 tmpfs，加一次 28MB + 解包；剩余空间不足 70MB 就改用 `/var/tmp`。

顺带把校验的**实际含义**写进 README：这一层挡得住下载截断（28MB 下载中断是最常遇到的）、CDN 半截文件、资产与清单不一致；挡不住能同时替换 `.sh` 与 `SHA256SUMS.txt` 的攻击者 —— 那种情况下唯一凭据是 TLS，脚本无法自证。不写清这句，README 上的"已校验"就给了超出它能力的安心感。

### 坑 2：真 bug —— 重配置一定会换掉 secret

测"换个端口重跑"时发现：端口改了，secret 也换了。原因很直白 —— `SECRET=auto` 这条路径**从来不看已有配置**，每次都重新随机。也就是说"我改个端口"会静默作废所有已接入客户端的链接，而用户根本不会预期这件事。

修法：默认沿用。从旧配置的 `[access.users]` 表里用 awk 抠出那个 32 位十六进制值继续用；要换得显式 `--new-secret`，并且会打印"所有已接入客户端的链接都会失效"。awk 里限定表段的作用是把"从配置里抠凭据"约束成"从那张已知的表里抠"，不把任意上下文变成凭据来源。

这个 bug 之前没暴露，是因为上一轮回归只测了"同端口重配置"，看的是 `NRestarts` 和配置一致性，没断言 secret 不变。**回归要断言"不该变的东西没变"，只断言"应该生效的生效了"会漏掉这一类。**

### 坑 3：测试脚本自己把日志吞了

第一轮验收 8 个 FAIL，其中 5 个是测试脚本的错：`strip-ansi.sh` 只接受**文件参数**，我当 stdin 过滤器用了（`... | bash strip-ansi.sh > log`），于是 `/tmp/b1.log` 是空文件，所有 `grep -q` 全 FAIL。`script` 造 pty 的输出还带 ANSI 与 CR，要 `sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r/\n/g'` 清洗。

区分得清楚：那 5 个是**断言失效**（假失败），另外 3 个是**真失败**（secret 变了）。全绿和全红一样会掩盖问题，逐条看失败原因才有意义。

### 坑 4：改了安装器却拿旧的 bundled 去测

第二轮 T3 仍失败，因为 `$DIST/install-telemt-bundled.sh` 内嵌的正文还是打补丁之前的 `install-telemt.sh` —— 补丁只改在仓库里。**bundled 是产物，改完源脚本必须先 `pack-install.sh` 重打包**，否则测的是过期代码。重打包后 73/73 全绿（含 SHA256 校验拦截、临时目录清理、443 低位端口、`--api-port 0`、secret 沿用与 `--new-secret` 两个方向）。

### 端口这块现在验证到什么程度

- 安装时任意端口：配置、`ss` 监听、接入链接 `port=` 三处一致
- 同一实例重跑换端口：新端口进入监听、旧端口立即释放、`NRestarts=0`、secret 与链接不变
- `--port 443`：单元按需写入 `CAP_NET_BIND_SERVICE` + `AmbientCapabilities=`，服务仍以非 root 运行并能监听 443；对照高位端口的单元**不含**这两行，说明是条件加的，不是一律赋权
- `--api-port 0`：控制 API 不再监听，配置里也不残留旧的 `127.0.0.1:<port>`
- 每个端口的 TLS 反验都要做（发 `Q` 应 `unexpected eof while reading`），换端口不等于换协议

## 发布文件名加前缀这一轮（v1.0.2）

三个下载文件原本一半带项目名一半不带：`install.sh`、`install-telemt-bundled.sh`、
`telemt-3.5.17-x86_64-linux-musl-static`。第二个还容易误读成"telemt 官方的 bundled 包"。
统一成 `mtp-proxy-install.sh` / `mtp-proxy-install-bundled.sh` /
`mtp-proxy-telemt-3.5.17-x86_64-linux-musl-static`，一眼能看出是谁的东西；
裸二进制名字里的 `3.5.17-x86_64-linux-musl-static` 是有信息量的（上游版本 + 目标三元组），保留。

`SHA256SUMS.txt` 不改：它是 `sha256sum -c SHA256SUMS.txt` 的惯用名，加了前缀反而不好找。

### 改名是单向门，得写清楚

- 旧 Release（v1.0.0/v1.0.1）的文件**不动**，旧链接继续有效，按那一份的哈希验。
- 新引导器加了候选列表：先试新名，取不到再试旧名。所以"拿新引导器钉旧 tag"仍然可用
  （内网镜像、离线场景就靠这个）。两个都取不到时把试过的地址全打出来。
- 反方向修不了：旧引导器只认旧名，而它默认查 `latest`，`latest` 换名之后就取不到了。
  它会明确报错而不是装错东西，但这条路确实断了。这是改名本身的代价，不是 bug。

### 顺带

- 仓库根的引导器源文件跟着改名，否则"仓库里叫 install.sh、下载下来叫 mtp-proxy-install.sh"
  这种错位要在 README 里反复解释，不如一开始就一致。
- 安装器"在同目录找二进制"多认一种 `mtp-proxy-*-x86_64-linux-musl-static`。原来两个 glob
  （`$SERVICE-*`、`telemt-*`）都锚在行首，带前缀的名字一个都不匹配 —— 这种"只是多了个前缀"
  的改动最容易漏掉按前缀匹配的地方。命中时现在会打印用的是哪个文件。
- README 的校验值表由脚本从实际文件算哈希填进去，不手填。这次靠断言挡住了一次漏改：
  我按"5 处旧名"写死预期，实际 6 处（第 6 处在"分两步下载"那句里），断言直接失败退出，
  README 没被写成半截。

### 钉版本的 URL 一直是错的（v1.0.3）

改名验收时加了条"新引导器钉住 v1.0.1"的用例，结果退出 1。原因是 GitHub 的两条下载路径**不通用**：

```
releases/latest/download/<资产>          200
releases/download/<tag>/<资产>           200
releases/<tag>/download/<资产>           404
releases/download/latest/<资产>          404
```

`url()` 之前一律拼成第三种。`TAG=latest` 正好落在对的形状上，所以一行安装一直正常；
而我在注释和 README 里推荐的 `TELEMT_TAG=v1.0.x` 从来没通过过。现在按 `TAG` 是否为 `latest` 分两条路拼。

**为什么之前的测试没抓到**：兜底用例用 `file:///tmp/fakerelease/latest/download/...` 造目录，
只覆盖 `latest` 一条路径。假环境如果照抄"我以为的真实世界"，就只能证明假设自洽 ——
关键路径上至少要有一条真打外部系统的用例。现在补了两条：钉 v1.0.2 走新资产名、
钉 v1.0.1 走旧资产名兜底，都退出 0 并进到安装器摘要。

顺带：`sudo TELEMT_TAG=x bash` 在 `env_reset` 下可能被吃掉，示例统一改成 `sudo env TELEMT_TAG=x bash`。

### 校验值表差点停在过期值上

修 URL 那一步里用了 `re.findall` 做表格替换，模式写成以 `| ` 开头 —— 竖线在正则里是"或"，
整个模式等于"空串 或 表格行"，于是能匹配空串，`findall` 返回上万个空匹配。断言
`len(m) == 1` 立刻失败退出，README 没被写成半截（这是断言该有的样子）。但那一步在
同一个脚本里排在提交之前，脚本没开 `set -e`，后面照样 commit + push 了 —— 于是
README 的校验值表停留在 v1.0.2 的引导器哈希，而 Release 已经是 v1.0.3。

两个教训：

- 表格替换用**整行前缀匹配**，别把表格分隔符当正则；真要正则就得转义 `\|` 并让模式锚定行首。
- 多步脚本里"生成文档"这步失败必须让整条流水线停下，否则会出现"代码是对的、文档是旧的"
  这种最难发现的错配。发布类脚本一律 `set -euo pipefail`，中间步骤用 `|| die` 显式拦。

## 加管理菜单、`mtp` 快捷命令与三行接入信息（v1.0.4）

需求是三件：一开始给菜单（安装 / 卸载 / 改端口 / 改 secret）、接入信息分三行（链接地址 / 端口 / secret）、
加 `mtp status` 这类快捷命令。落地的地方全在安装器里，`mtp` 是安装时生成的。

### 改端口与换 secret 不能写成"再跑一遍安装"

最省事的实现是让菜单 3/4 直接重跑安装器带 `--port`，但安装会按**脚本默认值**重写限速、配额、模式，
而这些是当初独立调过的（`--max-ips` 默认 3，用户可能调成 20）。重跑一次"只改端口"就把限制抹平了，
而且不报错。所以这两个动作改成：在配置文件里只改对应那一行 → 重启 → 轮询确认新端口在听 → 失败就还原备份。
配置读写用同一份 `conf_get`/awk，不引第三方 TOML 解析器（目标机什么都有，但什么都不该假设）。

`--rotate-secret` 只在 `[access.users]` 恰好一条时动手，多于一条就拒绝并要求手工编辑 —— 自动挑一条改掉，
等于随机让一部分客户端失联。

### `cp -a` 还原备份会把配置权限带回 0600（实测出来的）

回滚路径写的是 `cp -a "$bak" "$CONF"`，看着很稳；但备份文件本身是 `chmod 0600`（含 secret，理应激进），
`-a` 会把**它的**权限和属主一起搬到线上配置上 → 服务用户读不到 → `Config error: Permission denied` →
systemd 反复重启。也就是说"回滚成功"这句话变成"服务永久起不来"。

测试是怎么暴露的：故意把单元换成 `ExecStart=/bin/false`，让改端口必然失败，于是走到回滚；
回滚后把真单元装回去 `systemctl restart`，端口 60 秒没起来 —— 一眼就是权限这条路。
现在 `restore_bak` 还原后显式 `chown root:<服务账号>` + `chmod 0640` 并把实际值打出来。

**顺带的一般结论**：只要用 `cp -a`/`install` 把备份变回线上文件，就必须重建权限，别指望备份的权限
等于线上该有的权限 —— 备份通常按"最安全"来存，线上按"服务能用"来要求，两者天生不一样。

### `mtp` 命令要把当初的 `--prefix` 烘进去

快捷命令自己不实现逻辑，全部转给安装时留底的那份安装器正文（遇到负载标记就停，只存正文，约 30KB
而不是 28MB）。第一版转的时候只带 `--service`，结果用 `--prefix /opt/g1` 装的隔离实例一律被报"没装过"：
留底安装器默认 `PREFIX=/`，去 `/etc/g1/g1.toml` 找配置。现在把 `--prefix` 一起烘进命令里
（留底本身就在该 prefix 下面，值天然对得上），实例清单 `services` 也是按前缀各存一份，
所以 `mtp -s` 只会在同一前缀内选实例，跨前缀互不干扰。

（这里当时写「只存正文」其实不准确：打包器是在正文之后才追加 `exit 0` 收尾块和负载的，
所以「遇到负载标记才停」会把那个收尾块一起留在留底文件里，比仓库那份多 357 字节。
到 v1.0.7 才真正做成逐字节相同，见下面 v1.0.7 那节。）

### 安装脚本没开 `set -e`，所以这一段必须自带收尾断言

调用点写成 `install_helpe`（少一个字母）时，bash 只打一行 `command not found` 就继续往下走，
安装"成功"结束，但机器上根本没有 `mtp`。安装器整体是 `set -uo pipefail`（不带 `-e`，因为它大量依赖
"命令失败也继续"的分支），这种地方只能显式检查：`install_helper` 最后确认 `$HELPER` 与留底文件真的在，
不在就 `warn` 明说"安装已完成但 mtp 不可用"。

同类问题还有一个来源：**从 Windows 往编译机传文件时少了一个字节**（本地 50948、远端 50947，
正好是那个 `r`）。以后上传一律"本地 SHA256 == 远端 sha256sum"才继续（本地一个上传脚本负责传完就验）。
这次如果不是恰好 `command not found` 打印出来，很难想到是传输掉了字节。

### 菜单不能挡住原来那一行命令

`curl | sudo bash` 的老用户期待的是"直接开始装"。所以规则写成：命令行给了动作参数就不弹菜单；
`--yes` 或 stdin 不是终端也不弹（沿用既有的"非 tty 自动切 `--yes`"）；只有真 tty 才弹。
引导器本来就把 stdin 接回 `/dev/tty`，所以管道里菜单能正常显示 —— 这条是实测的，
用 `script -qec` 造 pty 灌 `printf '0\n'` 之类输入跑的（直接 `echo 0 | bash 安装器` 测不到菜单，
那样 stdin 是管道，走的是非交互分支）。

菜单的 `read` 必须处理 EOF：读到 EOF 就取默认动作（未安装→安装，已安装→看信息），
否则 `continue` 会再次 read 到 EOF，无限循环把终端刷爆。

### 测试怎么写的（117 项，`test-menu.sh`）

隔离前缀 + 独立服务名（`/opt/g1` 上装 `g1`、`g4` 两个实例测多实例路径），跑完自己清干净。
值得一提的几条，都是会骗人的写法：

- **"三行"要在接入信息那一段里数**。安装摘要"将写入的配置"里本来就有 `  端口  …` 和 `  secret  …`
  两行，全文正则一起数会得到 5 行。先按"接入信息"标题切出尾部再数。
- **`ss -Htln "( sport = :$p )"` 即使没匹配也返回 0**，所以 `chk '端口在听' ss ...` 永远通过。
  必须再 `grep -q ":$p "`。
- **健康检查那行打印的是响应体不是 `200`**，测试期待 `200` 白失败一次。
- 卸载这类破坏性动作，先测**拒绝路径**（非交互不带 `--purge` 必须退出非 0 且服务还在），
  再测真删，最后验证"别的实例还在时 `mtp` 命令不被误删""最后一个实例卸载后 `mtp` 一并删"。
- 快捷命令这类生成物先 `bash -n`，再查它是否带生成标记（卸载时靠这个标记判断
  `/usr/local/bin/mtp` 是不是自己生成的，别把别人放的同名程序删了）。

## 没有 iproute2 的机器，与卸不干净的前缀（v1.0.5）

两条都是 v1.0.4 发完之后自己复验和翻代码翻出来的，不是用户报的。第二条是真会让安装失败的 bug。

### 卸载把一串空壳目录留在原地

`--prefix /opt/x` 装的实例跑 `--purge` 之后，文件和单元、账号都删干净了，但
`/opt/x/etc/x`、`/opt/x/var/lib/x`、`/opt/x/usr/local/bin` 这些空目录还在。功能上无害，
可对一个交付物来说，"看着像没卸干净"本身就是缺陷。加了 `prune_empty_of`：从被删路径的父目录
往上 `rmdir`，非空即停，而且只在 `$PREFIX != /` 时做 —— 系统前缀里的 `/etc`、`/usr/local/bin`
就算空了也不轮到我们来删。

### 没装 iproute2 的机器上，一次正常安装会被判成「启动超时」并回滚

v1.0.4 里所有端口判断都写死了 `ss`。问题在于 `ss` 不存在时，
`ss ... | grep -q ":$p "` 的结果是「没匹配」，跟「这个端口确实没人听」在代码里完全同一个值，于是：

- 端口占用预检：永远放行 —— 这一条无害，最多晚点发现冲突；
- 装完之后的就绪等待：90 秒内永远等不到「在听」→ 走 rollback → **一次本来成功的安装报失败**。

踩中的人群不小：Alpine 这类精简系统默认不带 iproute2，而这个项目的产物正是 musl 静态二进制，
拿它的人里用 Alpine 的不会少。v1.0.4 的发布复验全在有 `ss` 的 Debian 上跑，所以一点没露出来。

修法是把「查不到」和「没在听」分成两回事。`port_listening` 按 `ss` → `netstat` → 真连一次 TCP
的顺序探，返回三态：`0` 在听、`1` 确定没在听、`3` 说不准。只有 `1`，或者 `3` 且服务也没起来，
才允许回滚；`3` 且服务 active 就明确说「无法确认监听」，而不是把装好的东西拆掉。
`mtp status` 同理显示 `监听: 未知（本机没有 ss/netstat）`，不显示「否」。

这里差点写错一处：`3`（说不准）时如果立刻 break 出去看 `is-active`，慢启动会误报 ——
telemt 完全可能已经 active 但还没 bind 端口。所以「说不准」时要**继续等满预算**，
只在预算耗尽后拿服务状态当兜底依据。

### 「少装一个工具会怎样」这类坑怎么测

`test-noss.sh` 的思路，比真去找一台 Alpine 便宜得多：

- 用 `sed` 把安装器里的 `port_listening` 原样抽出来，直接测判定矩阵（测的就是要上线那份实现）；
- 用 `unshare -m` 开一个挂载命名空间，把 `/usr/bin` 换成一份「少了 `ss` 的软链视图」，`command -v ss`
  才真的为空（v1.0.6 更正：先前这里写的是「bind 一个不可执行文件盖住 `/usr/bin/ss`」，**那样对 root 无效**，
  详见下面 v1.0.6 那节里的「藏工具的正确做法」）；
- 造 netstat 分支：往 PATH 前面放一个假 `netstat` 脚本，顺便验证 `[:.]$p[[:space:]]`
  这个匹配不会被 `20991` 误命中成 `2099`；
- 再在这个「没有 ss」的命名空间里跑完整安装、`mtp status`、`mtp port`、卸载。

顺带一条通用教训：凡是 `command -v X` 之外的「外部工具是否存在」都要想清楚缺了怎么办。
上一轮同类的问题是 `ss` 的退出码不可信（见 v1.0.4 那节），这一轮是 `ss` 可能根本不存在。

## `生产者 | grep -q` 在 pipefail 下的假阴性（v1.0.6）

v1.0.5 发完自己复验时翻出来的，是上一条那个修复**自己带进来的**坑，性质比它修的问题还严重一点：
在「没有 `ss`、只有 `netstat`」的机器上，`port_listening` 会把明明在听的端口说成「确定没在听」。
而「确定没在听」正是允许回滚的那个值 —— 一次正常安装照样被误判成启动超时并回滚，v1.0.5 想修的
东西一件没修好。

### 机制

安装器与 `mtp` 命令开头都是 `set -uo pipefail`。在这样的 shell 里：

```bash
if netstat -tln 2>/dev/null | grep -qE "[:.]$p[[:space:]]"; then return 0; fi
```

`grep -q` 一命中就退出并关掉读端；`netstat -tln` 会把整机监听列一遍（几十行很常见），命中行往往
排在前面，它后面还有几十行要写 —— 写到一个没人读的管道上就是 `SIGPIPE`，`netstat` 退 141。
`pipefail` 让整条流水线取「最后一个非零」，于是这条 `if` 判**假**：匹配成功了，代码却当没匹配。

三类写法按危险程度排：

| 写法 | 会不会踩 | 原因 |
| --- | --- | --- |
| `netstat -tln \| grep -q` | 会，最狠 | 生产端是多行、多次 `write` 的外部命令 |
| `readelf -d \| grep -q NEEDED` | 会，看输出量 | 同上；命中行在前、后面还有内容时中招 |
| `printf '%s' "$x" \| grep -Eq` | 基本不会 | 一次写入且远小于管道缓冲，写完就结束 |

`ss -Htln "( sport = :$p )"` 有过滤，通常只吐一行，所以带 `ss` 的机器几乎看不出来 —— 这坑又一次
只在「精简系统」那边发作，跟 v1.0.5 那个是同一批人群。

### 复现

不用装 Alpine，把 netstat 换成一个「先吐命中行、停一下、再吐 300 行」的假货就稳定复现：

```bash
#!/bin/bash
echo 'Active Internet connections (only servers)'
echo "tcp 0 0 0.0.0.0:20933 0.0.0.0:* LISTEN"
sleep 0.4
for i in $(seq 1 300); do echo "tcp 0 0 10.0.0.$((i % 250)):9$((100 + i % 800)) 0.0.0.0:* LISTEN"; done
```

v1.0.5 的 `port_listening` 连测三次，三次都返回 `1`（说没在听）；改完之后三次都返回 `0`。

### 修法

一律先把命令输出收进变量，再匹配 —— 匹配阶段没有管道，也就没有提前关管道的人：

```bash
out=$(netstat -tln 2>/dev/null || true)
[ -n "$out" ] || return 3                          # 一个字都没吐：不能算「查过且没在听」
grep -qE "[:.]$p[[:space:]]" <<<"$out" && return 0 # 这里没有管道，$? 就是 grep 自己的
```

`ss` 分支用 `case $out in *":$p "*)` 更省一个进程。顺手补了一处新的「说不准」：`netstat` 存在却
什么都没吐（正常机器上不可能，`-tln` 一定带表头），说明检测本身不可信，按 `3` 处理而不是 `1`，
绝不拿它当回滚依据。

同样形状一共四处，全改了：`port_listening` 的 ss/netstat 两档、`port_owner_is_self`、
`mtp status` 里那格「监听: 是/否/未知」，以及 `check_binary` 里 `readelf -d | grep -q NEEDED`
（这条的后果是**动态链接的产物可能被当成静态单文件放行**，虽然实际概率低，但它是「静态单文件」
这个卖点的唯一自检）。现在自检改成收 `NEEDED` 行再判空，并且加了回归：拿 `/usr/bin/true`
（动态链接的 ELF）喂 `--binary`，必须被「动态依赖」这句话拦下、且一个文件都不落盘。

### 测试脚本自己也中了同一枪

- `test-noss.sh` 里 `mask mtp status | grep -qE "端口 +$NEWPORT +监听: 是"` 报了个 FAIL，
  而实际输出是对的 —— `mtp status` 分好几段打印（中间还 `systemctl`、`curl`），`grep -q` 提前
  退出让它吃了 SIGPIPE，141 被 `pipefail` 算进断言。**断言本身是假的**，改成先落文件再 `grep -q 文件`。
- `test-menu.sh` 收尾那条「端口残留」检查 `ss -Htln | grep -qE ':209[0-9][0-9] '` 更糟：它是
  反向断言，SIGPIPE 让流水线失败 → 走 `|| ok` → **有残留也会报「无残留」**，一台假阴性制造机。
  改成 `ss … | grep -E … || true` 收进变量再判空（`grep` 不带 `-q` 会读完，不存在提前关管道）。

教训一句话：**开了 `pipefail` 之后，`X | grep -q` 不能当「有没有匹配」用**；要判匹配就先把输出
收成变量。这条同样适用于 `| head -n 1`（head 提前退出同样会打死生产端），区别是它的输出通常
在赋值语句里、退出码没人看，才没酿成事。

### 藏工具的正确做法（更正上一节的写法）

要在测试里假装某个工具不存在，实测过三种办法，只有最后一种能用：

1. `mount --bind` 一个不可执行文件盖在 `/usr/bin/ss` 上 —— **对 root 无效**：`command -v ss`
   照样列出它（bash 的 `command -v` 只看 PATH 里有没有同名文件，root 的判据不要求可执行位），
   于是测试以为藏住了，实际安装器还是会去执行它，拿到 permission denied 被 `2>/dev/null` 吞掉。
2. `mount --bind` 一个空目录盖到文件上 —— `mount` 不允许（`wrong fs type`）。
3. 能用：先 `mount --bind /usr/bin /tmp/x-orig` 把原始目录保住，`cp -as` 生成一份软链视图、
   从视图里 `rm` 掉 `ss`，再把视图 `mount --bind` 回 `/usr/bin`。这样 `command -v ss` 真的为空，
   其它 913 个工具一个不少，宿主的 `/usr/bin` 一个字节没动（只在挂载命名空间里生效）。

两个必须注意的细节，都是踩出来的：

- **视图要放 `/tmp`，不能放 `/root`**：`/root` 是 `0700`，安装器 `chmod 0640 root:服务账号` 之后
  还要以那个账号试读配置，软链视图在 `/root` 下会让它穿不过去，于是安装器自己的「配置可读性」
  检查失败，看着像被测代码有 bug。
- **每次调用一套独立目录**（`mktemp -d`）：上一次命名空间里可能有进程还活着（比如 `mtp port`
  之后的 `journalctl`），它的挂载会让下一次复用同一目录时 `rm -rf`/`cp -as` 静默失败，`mask`
  什么都不输出 —— 表现成「管道里一个字节都没有」，非常难查。顺手加上 `--propagation private`，
  避免子命名空间里的 bind 传播回宿主（复查过：这台机器上没传播，但没必要赌）。

## 留底副本与仓库那份对不上、只读命令的假警告（v1.0.7）

这一版没有新功能，是把两件「看起来无害、实际会在审计时说不清」的事做干净，顺带把接入信息
拆成手填客户端更好用的四行。

### 留底安装器比仓库那份多 357 字节

`/usr/local/share/mtp/install-telemt.sh` 是 `mtp` 快捷命令的执行后端，也是用户最容易拿来
和仓库对哈希的一份文件。它的生成方式是「从 `$0` 里 awk 到负载标记就停」，看上去只取正文，
但打包器是在正文之后**先追加了 `exit 0` 收尾块，再追加负载**的，于是那个收尾块被一起留下：

```
前 58282 字节与发布正文逐字节一致
尾部多出来的部分：357 字节   ← 几行注释 + exit 0
```

行为上先确认它没咬人：拿发布正文和留底副本对九条已知路径各跑一遍比退出码（端口非数字、
端口越界、服务名非法、前缀不可写、模式非法、换 secret 又拒绝确认、看接入信息、dry-run
重新配置、`--help`），九条全同，失败仍是 1、成功仍是 0。所以脚本末尾那个 `exit 0`
当下没有掩盖任何失败 —— 但它是**以后会咬人的形状**：谁在末尾前插一段没有显式 `exit` 的分支，
「走到头」的退出码就被强改成 0，`mtp port` 这类委托调用会把软失败报成成功。

修法是三处配合，关键是别指望人记住「差 357 字节是正常的」：

1. 打包器在正文之后、收尾块之前先写一行 `# __TELEMT_BODY_END__`；
2. 安装器留底的 awk 改成 `(BODY_END|PAYLOAD_BEGIN)` 任一出现就停 —— 老打包产物没有新标记，
   仍按负载标记停，退化成原来那份（多一个收尾块），不会装失败；
3. 打包器加**校验四**：用安装器同一条 awk 从产物里切回正文，`cmp` 必须与源脚本逐字节相同，
   否则删掉产物退出。于是「装完机器上那份 == 仓库那份」从一句承诺变成打包时就成立的机器保证。

留底写完后再自检一次：文件里若还出现任一 `__TELEMT_*__` 标记说明切割点不对，`warn` 出来
（只警告不删文件 —— 留底是 `mtp` 的后端，宁可带着瑕疵可用，不能删掉让用户没法改端口）。

### `mtp link` 在管道里会冒一句假警告

`ssh 主机 mtp link` 或 `mtp link > f` 时 stderr 会出现「标准输入不是终端，改用默认值」。
可 `--show-info` 只从配置里读三个值打印，没有任何东西用默认值填空 —— 这句话在这里纯误导，
会让人以为自己的配置被改了。`mtp status` 恰好把 stderr 吞掉（`run --show-info 2>/dev/null`）
才一直没露出来。

修法是给那条 tty 警告加条件：非 tty 仍然把 `YES` 置起来（该走默认值还是要走，否则 `read` 卡死），
但只有**可能提问**的动作才警告。现在只有 `show-info` 例外，`--install/--uninstall/--change-port/
--rotate-secret` 照旧警告。回归：非 tty 下 `mtp link`，要求 stderr 一个字节都没有。

### 接入信息由三行改四行

原来的三行里，地址只出现在 `链接地址` 那条 `tg://proxy?server=…` 里。有些客户端（部分桌面端
和第三方客户端）不认 `tg://` 链接，只给服务器/端口/secret 三个输入框，于是用户得自己从链接里
把 IP 抠出来。现在固定四行：

```
  链接地址  tg://proxy?server=1.2.3.4&port=8443&secret=dd……
  服务器    1.2.3.4
  端口      8443
  secret    dd……
```

`链接地址` 那行一个字没动（一键导入仍然有效），新增的是 `服务器`。改动只在安装器的 `show_info()`
一处，`mtp status`、`mtp link`、装完打印、菜单第 5 项全部从它取，不存在两处格式打架。

测试侧跟着改的三处，都是会漏的：

- 「正好四行」的计数正则要加 `服务器`，而且**只能在接入信息那一段里数** —— 安装摘要
  「将写入的配置」里本来就有 `  端口  …` 和 `  secret  …` 两行，全文数会得到 6；
- `mtp status` 里「端口」出现两次（状态行 `  端口  20901  监听: 是` 与信息行 `  端口  20901`），
  比对 status 与 link 时得用 `^  端口 +[0-9]+$` 把状态行排除，或者干脆只比 链接地址 与 secret；
- 留底副本的哈希断言从「前 N 字节一致」升级成「整文件 `cmp` 一致」，旧包场景不再用哈希判。

### 顺带记一笔：文件在「上传途中」被静默改写

这一版打包前遇到一件比改代码更值得记的事。发布用的上传脚本会在「拷贝完成」之后，再跑一条内联命令去 CRLF：

```
本想执行:  sed -i "s/\r$//" /staging/x.sh     （删掉行尾的回车间符）
实际执行:  sed -i "s/r$//"  /staging/x.sh     （反斜杠在半路丢了 -> 删掉行尾的字母 r）
```

从 Windows 侧的 shell 把这种**带反斜杠转义**的命令字符串交给 SSH 客户端时，反斜杠会在参数拼装中丢掉，
于是它把**全文每一行行尾的字母 `r` 删掉**了：

```
install_helper        ->  install_helpe      （脚本末尾那句调用变成 command not found，
                                               装完不再生成 mtp 快捷命令与留底副本）
local n new bak cur   ->  local n new bak cu （cur 意外变成全局变量）
只有一处 fi 结尾的行   ->  f                   （某测试脚本的 fi 被打坏，语法直接崩）
```

三个特征让它特别难发现：**不报错**（sed 成功执行）、**行数不变**、**只有以 `r` 结尾的行受影响**
（中文文档几乎看不出，脚本恰好两行中招）。暴露它是因为一次隔离安装的最后打印了
`install_helpe: command not found`，回头比对才注意到机器上的文件与本地哈希不同。

结论与这类工作流的规矩：

- **传输链路上绝不做内容改写**。要 LF 就在源头保证 LF（本仓库的文件本来就是纯 LF），
  上传工具只负责「传 + 逐字节核对 `sha256`」，核对不过就重传；
- **任何需要在远端执行的、带引号或反斜杠的逻辑，都写成脚本文件传上去再执行**，
  不要拼在内联命令里 —— 同一类事故还有一次是内联命令里的 `$( )` 被远端拆成别的命令；
- Windows 侧的 `.ps1` 保持纯 ASCII：Windows PowerShell 5.1 在没有 BOM 时按当前 ANSI 代码页读脚本，
  多字节字符可能吃掉紧跟其后的引号，表现为「字符串缺少终止符」这种指不到真正原因的错误。

## Debian 12 上读不出 secret，以及更糟的「静默换密钥」（v1.0.8）

### 现象与定位过程

用户的一台 VPS（Debian 12 bookworm）装好之后 `mtp link` 报「读不出 secret（配置文件被手工改过？）」，
`mtp secret` 报「本机配置里有 0 条用户」，`ops/check-config.sh` 数出来的合法条目是 0。
现场取证给出的却是「配置完全正常」：

```
文件 550 字节，mtime 与安装时间一致
[access.users] 下的 me 行是 32 位小写十六进制、无 CR、无 BOM
用严格 sed 取出来正好 32 位     <- 说明人眼与 sed 都读得出来
```

也就是说：文件对、权限对、awk 存在，**只有我们那条 awk 拿不到东西**。把安装器里那条 awk
逐字抽出来，在这台机器上跑是空输出；拿到编译机（Debian 13）上跑就有。于是问题一定在 awk 实现本身。

一条命令分清了各家实现（`awk 'BEGIN{exit !/a{10}/ ? 0 : 1}'` 式的对拍）：

| awk | 版本 | 认 `a{10}` 区间表达式吗 |
|---|---|---|
| bookworm 自带 mawk | 1.3.4-20200120 | **不认**（`{n}` 被当成字面量字符） |
| trixie / 测试机 mawk | 1.3.4-20250131 | 认 |
| gawk 5.2.1 | | 认 |
| busybox awk 1.37 | | 认 |

`mawk` 在 2020 版里根本不支持 ERE 区间表达式，而且它不报错：正则里 `x{32}` 退化成
「字面量 x 后面跟 `{32}`」，永远匹不上。v1.0.7 的 `conf_first_user()` 正是
`match($0, "\"[0-9a-f]{32}\"")`，在这类机器上恒定返回 0。

顺带解释了两个「看起来矛盾」的细节：
- 同一个脚本里读 `port`、`advertised_host` 一直正常 —— `conf_get()` 从来没用区间；
- `grep -E '"[0-9a-f]{32}"'` 也正常 —— 那是 GNU grep 的 ERE，与 awk 无关。
所以只有「读 secret」这一条路断了，测试机上又恰好全是支持区间的 awk，四套回归一次都没抓到。

### 真正严重的是连带后果

`do_rotate_secret` 里有一句 `OLD_SECRET=$(conf_get me)`（走的是另一条读法），而 `conf_user_count`
用同一条坏 awk 数用户。老 awk 下重装/重配置的路径变成：

```
读不到旧 secret  ->  当成「没有旧值」  ->  生成一把新密钥  ->  照常 restart
```

**没有任何提示**。已接入的客户端当场集体作废，而 README 承诺的是「重跑同一行命令 secret 不变」。
这一条被定成本项目迄今唯一的 P0：不是「某个命令报错」，而是它悄悄改了用户唯一的密钥。

### 改法（按「不许悄悄改」优先）

1. 所有 awk 程序**禁用区间表达式**：先宽松匹配十六进制串，再用 `length()==32` 判长度。
   两处读取（`conf_first_user`、`conf_user_count`）与两处改写（rotate 用的 inline awk、`ops/check-config.sh` 的两段）一起改。
   顺手把字符集放宽到 `[0-9a-fA-F]`：十六进制大小写等价，telemt 自己两种都认，v1.0.7 只认小写。
2. **读不出旧 secret 时直接失败，绝不生成新密钥**。`do_rotate_secret` 现在在没有 `--new-secret`
   而配置里读不出旧值时 `die`；只有明确给了 `--new-secret` 才允许换。
3. 报错必须给原因。新增 `conf_read_reason <文件> <表名>`，分因回答：文件不存在 / 读不了（权限）/
   没有 awk / awk 跑不起来 / 没有这张表 / 表里第一行形状不对（打码后原样贴出现场，并附 awk 是谁、什么版本）。
   以前统一说「被手工改过」，害得人先怀疑自己。
4. `//etc/telemt/telemt.toml` 一并归一：`PREFIX=/` 与路径直接拼接的结果。做法是 `norm_prefix()`
   压重复斜杠去尾斜杠，另外派生一个空串的 `PROOT` 专门拼路径（根前缀时 `"$PROOT/etc/x"` 得到 `/etc/x`），
   显示仍用 `PREFIX`。功能上 POSIX 下连续斜杠等于一个，但它在单元文件里，菜单是从单元里读路径的，
   人看到的就像坏了。

### 测法：不许再用「我以为 awk 都一样」的假设

临时缓解办法是 `apt-get install -y gawk`（Debian 会把 `awk` 切到 gawk），但**不能只靠这个当结论**。
新增 `test-awk.sh`（66 项）：从 Debian pool 取那颗真的 bookworm `mawk`，用 PATH 垫片顶上 `awk`
（垫片只影响测试进程，不给正式脚本加 `MTP_AWK` 之类的后门 —— 加了又删掉了），然后逐条跑
「装 / `mtp link` / `mtp status` / `mtp port` / 重配置沿用旧 secret / `mtp secret` / `check-config.sh` 计数」，
并含两个反例：

- 故意把 `me` 写成 31 位（形状不对）后重跑安装命令：**必须非零退出、配置一字未动**，
  而报错里要出现「读不出」与现场原因；此时只有 `--new-secret` 才换得掉；
- `me` 写成大写十六进制：必须读得出，链接里显示时统一成小写。

`//` 归一验到真实产物：单元 `ExecStart` 是 `/usr/local/bin/<svc> run /etc/<svc>/<svc>.toml` 单斜杠、
`mtp status` 与菜单头部都不含 `//`（挑双斜杠时要放过 `tg://` 与 `http(s)://`，那是正常内容）。
测试脚本自己踩的三个坑也记一下，它们都是「断言写法让 bug 看起来像测试通过/失败」：
静态断言要跳过注释行（否则抓到讲解这个 bug 的那句注释）；造「坏形状」现场不能再用依赖区间的
`grep -oE` 自证，改成字面量比对；卸载在非交互下不带 `--purge`/`--keep-data` 会按约定拒绝而不是删。

### 教训

- **凡是用正则读自己写出去的关键文件，都要问一句「这台机器上的 awk 是谁」。** 正则方言差异在
  开发机上永远不出声；写的时候优先用 `length()`、`index()`、`substr()` 这类各家都一致的构造。
- **凡是会「改密钥」的代码路径，读不到旧值时唯一安全的默认是报错。** 拿不到就当没有、
  然后生成新的，是把一个可诊断的小故障换成一个不可恢复的事故。
- 回归环境要能装下「更老的那个 awk」。测试机是 trixie（awk 很新），这类问题结构上不可能被抓到，
  所以得手动取一颗老二进制并钉进测试里，而不是换发行版重跑一遍。

## 界面与交互重做一轮，顺手修掉界面暴露出的隐患（v1.0.9）

需求是「界面搞美观一点」。定范围时先说清不做什么：**不上 ncurses/whiptail**（多一个依赖或多一坨
转义码，而 `curl | bash` 与非终端场景照样得退化成纯文本），**接入信息那四行的格式一个字节不改**
（那是被测试和客户端手填流程钉住的东西）。剩下能做的是：颜色与符号、菜单头部给状态、提问分组并
能就地看说明、下载进度条、`mtp status` 的健康检查折行。

### 界面暴露出的隐患才是这一版的正事

把提问逐屏抓下来看，发现一件比配色严重得多的事：**重配置只沿用 secret，端口/绑定/模式/用户名/限速
全部退回出厂档**。README 教的是「重跑那一行命令就能改设置」，而那行命令不带 `--port` —— 于是：

- 交互模式：屏幕上问的是 `监听端口 [8443]`，人以为没记住旧值；
- `--yes` 模式：直接把端口写成 8443。**已在跑的实例被换端口，客户端立刻连不上**。

所以 v1.0.9 的实质改动是「沿用现有配置」：已有 `$CONF` 时，端口、`[[server.listeners]].ip`、模式、
用户名、客户端地址、控制 API（含「本来就关着」这一状态）、使用限制那六项，全部先读成默认值；
显式带过的参数以命令行为准（每项一个 `*_GIVEN` 标记）。屏幕开头打一行
`重新配置，沿用现有配置的：/ 端口 20913 / 控制 API 20914 / …`，让人一眼看清这次没在动什么。

两个细节：

- **换算必须整除才认**。配额按字节存（`user_data_quota`），限速按 bps 存。`apply-limits.sh` 这类
  外部脚本可能写过非整 GB / 非整 Mbps 的值，此时宁可退回默认值重问一遍，也不能把 37.5GB 读成
  37GB 再写回去 —— 「读配置把配置读小了」和改坏端口是同一类事故。
- **`mtp port` / `mtp secret` 不受影响**：它们走 `--change-port` / `--rotate-secret`，在动作分派处
  就 `exit`，根本不进这段；那两条路径本来就只替换单个键（v1.0.5 起由回归钉着）。
- **每一项都要有 `*_GIVEN` 标记，继承不许盖掉命令行**。第一版给限制那六项做继承时漏了这一步：
  `--down-mbps 30` 重跑，被旧配置里的 `50000000` 顶掉，屏幕上的摘要写着 50，写出去的也是 50 ——
  人以为改了，其实什么都没改，比「退回默认档」更隐蔽（默认档至少看着像默认值）。是 `test-oneclick.sh`
  里那条「限速 30Mbps 进 API」的断言抓出来的：它查 API 的 `/v1/users` 回报，不看屏幕。
  现在六个限制参数各自有 `MAX_CONNS_GIVEN` 这样的标记，继承了哪几项就只往「沿用」那行里写哪几项。
- **命令行给了限制参数就是想加限制**：旧配置没开限制时也会照开（`--no-limits` 是另一种明确表态，不走这条）。

### 颜色与符号：判据是「是不是终端」，不是「LANG 像不像 UTF-8」

`log/die/warn` 统一走 `ok/bad/note/gsec` 四个 helper，符号 `✓ ✗ ! ·`，颜色只在 `[ -t 1 ]`（正文
输出）或 `[ -t 2 ]`（引导器的进度条走 stderr）时为真才给。两条硬要求由测试钉住：

- 非终端（`curl | bash`、CI、留档）**一个 ESC 都不许出现**；
- 非 UTF-8 环境（串口控制台、`LANG=C`）退化成 `[ok] [!!] [!] -`，不能出乱码。

UTF-8 的判据用 `locale charmap`。这里踩过一次：判据里顺手加了 `LC_ALL=C`，结果 `charmap` 永远
报 `ANSI_X3.4-1968`，彩色分支再也进不去，测试却「通过」（因为退化分支本来就该存在）—— 判据本身
被判据的条件写死了。

### 中文列对齐：`%-Ns` 按字节补空格，中文一列必歪

选项说明、摘要的键名列以前想用 `printf '%-24s'` 对齐，一个中文三字宽是 9 字节但只占 6 格，
列必歪。做法：键名列按显示宽度手工数格（键名本身写等宽的四字/六字），选项说明列手工补空格；
再写一个复核脚本（`gj-ui-audit.sh`）在编译机上用 `python3` 按 East Asian Width 算真实显示宽度，
把每列起点列出来，出现两个以上起点就报警。这轮就靠它抓到选项 1 的说明列比其它项早一格。

### `ask` 的参数位：第 4 个是正则、第 5 个才是说明

给 `ask` 加「说明」参数时把它放在第 5 位，于是所有不带正则的调用必须显式传 `''`，否则说明文字
被当成正则用 —— 结果是**任何输入都不合法**，用户看到的是无限重问。第一版就踩在 `绑定地址` 和
`客户端地址` 两项上（它们本来没有正则）。同类坑：提示词末尾不能有换行（否则报错信息挤到下一行
开头），报错前补一个 `echo >&2`；EOF 且默认值也不合法时必须 `die`，不能继续循环。

### 提问的三条出口

- 直接回车 → 用中括号里的默认值（重新配置时那默认值就是现值）；
- `?` → 就地打印这一项的说明（谁在用、填错会怎样、装完怎么改），说明文案在 `H_*` 里集中写；
- `q` → 立刻放弃退出，此时还没写任何文件。

提问按五组分：监听与模式 / 接入凭据 / 客户端地址 / 使用限制 / 控制与自启。分组线长度按显示宽度
调过（分隔线正好 40 格）。摘要那一步多两个出口：`b` 只回头改其中一项（改完重打摘要再确认，其余
值不动），`no` 放弃。`--no-limits` 是明确表过态的，不再追问；但**旧配置里没开限制**时会照问一句
（默认 no）—— 否则「这次想开始加限制」的人只能去背命令行参数。

### 菜单：默认值必须「显示什么就执行什么」

以前菜单默认项是 1（安装），终端上却写着 `[1]`：已装的实例里手一抖回车就重写配置 + 重启服务。
现在默认值随状态变：**已装 → 5（只看接入信息）**，未装 → 1（安装）。头部把状态摊开：实例名与
是否已装、`systemctl is-active`、开机自启、当前监听端口、服务账号、配置文件路径（`sed` 出来并
去掉行尾空白，测试钉住「配置路径行不许有尾随字符」）。菜单里输 `?` 重打这份说明；非法输入提示
`请输入 1-5 或 0（输 ? 重看菜单）`。

### 健康检查那坨 JSON 折成一行

`/v1/health` 返回 200 多字符，以前 `mtp status` 原样打印，终端一窄就折三四行，输出形状全乱。
`health_summary()` 用 `sed` + `case` 折成 `ok:true（status ok，read_only false，构建 046149d0）`，
失败时原样贴回（错误信息比格式重要）。**安装器里和 `mtp` 模板里各有一份**，改一处必须改两处 ——
模板是 `@@STORED@@` 那套 sed 替换生成的，`test-menu.sh` 从 v1.0.4 起就专门有一节钉静态自检与
模板替换，这次把健康检查的断言也加进去。

### 引导器的下载进度条

28MB 那个资产在 `[ -t 2 ]` 时给进度条（`curl --progress-bar` / `wget --show-progress`，wget 先探
一次 `--help` 里有没有这个选项，老 wget 没有就退回 `-q`）。进度条写 stderr：`curl … | bash` 时
stderr 仍是终端，所以「管道执行 + 有终端」这种最常见的形态看得见动静，而 stdout 的日志仍是干净的。
判据测试不靠抓屏：直接数源码里 `--progress-bar` 出现 1 次、`&& [ -t 2 ]` 出现 2 次，加上非终端
日志里没有 ESC、没有一串 `#`。

### 读旧值的地方一律不写 `… | grep -q`，也不用 awk 续行

`is_num()` 用 `case` 实现（`''|*[!0-9])` 判非数字）。两处刻意不写 `printf | grep -q`：正文开着
`pipefail`，写成一串管道时生产端提前被关管道会吃 SIGPIPE 退 141，整条判定会被误判成失败。
`[[server.listeners]]` 的 `ip` 用一整行 awk 程序读，**不用 `\` 续行** —— v1.0.8 那类「老 mawk
静默读不出值」的坑就是方言差异，读不出 `ip` 等于把绑定地址悄悄改回 `0.0.0.0`。

### 测法

- `test-menu.sh` 新增一节（`=== 15g`）：装一条故意「不开限制 + API 用非默认端口」的实例，然后
  用 `--yes --dry-run` 重跑同一行命令，断言摘要里的端口 / API / 使用限制全是现值；再用 pty 喂
  输入流验菜单头部状态行、默认项是 5、`?` 重打菜单、提问处 `?` 出说明、`q` 放弃后配置一字未改、
  摘要 `b` 改完端口再 `no` 取消后盘上未变、非终端输出 ESC 为 0。pty 的输入流计数要把**菜单那一次
  `read` 也算进去**（`?` 也吃一次），少算一项就会验错位置。
- 另有两个不发布到仓库的自检脚本：一个逐屏抓（真装一个隔离前缀，把每一屏原文留下人工过一遍，
  顺带查 ESC 与列对齐），一个只读源码复核列宽并列出「五套回归里有哪些断言与界面文案绑定」。
- **本版实测到的程度**：全量重跑五套隔离回归 —— 菜单与 `mtp` 快捷命令 159 项、缺 iproute2 的降级
  41 项、一行安装与任意端口 77 项、部署与限制脚本 75 项、awk 方言 66 项，合计 418 项，失败 0；
  另有逐屏界面自检 32 项（含「非 tty 输出里一个 ESC 字节都不许有」「健康检查是一行结论」这类直接
  读字节的断言）。pty 只用在看菜单的那几处（`printf '…' | script -qec "bash …" /dev/null`），
  其余一律 `--yes --dry-run` 直接比 stdout。
- 写完先 `bash -n`：有一处 `|| bad` 的提示串里括号没配对，表现为「这一节所有断言一起不成立」，
  在 pty + `timeout` 的测试里完全看不出是脚本自己坏了 —— 跟当年那个被截成 `install_helpe` 的报错
  形状一样，是脚本坏了，不是被测代码坏了。

### 教训

- **界面是功能的一部分，它会暴露逻辑**。这版最有价值的改动不是配色，而是「重跑一行命令不该换掉
  你的端口」—— 它是把提问逐屏抓下来读才发现的。
- 界面断言只能钉**可观察的形状**：某一行的字面前缀、ESC 计数、行数、默认项数字。列对齐这种东西
  用源码复核脚本守比用 pty 抓屏稳（pty 里输入流计数一错，验的就不是你以为的那一屏）。
- 「美化」类改动也要跑全套回归：界面文案与几十条断言绑得很紧（`监听正常`、`将写入`、四行计数、
  `请输入 1-5`、`^  配置: …$`），改一句话就能让三套测试变红。

## 内网地址探测的真 bug 与只读自检 `mtp doctor`（v1.0.10）

四项一起做的版本：①修「客户端地址」把内网 IP 当公网地址的真 bug；②新增 `mtp doctor` 只读自检；
③菜单每项带一行说明、未安装的机器上 3/4/5 直接标出「还没装」；④装后命令清单补上 `doctor`。
另外把二进制的来源写准（此前 README 写「3.5.17 未修改源码」不够精确，见最后一节）。

### 真 bug：网卡地址不是公网地址

- **复现现场就是编译机**：Debian 13，网卡上只有一个 `10.x` 私网地址。v1.0.9 及更早的探测顺序是
  「路由源地址 → `ifconfig.me` → `hostname -I`」，最后那级兜底会把 `10.x` 写进接入链接 ——
  客户端拿到一个根本无法路由的地址，连不上还以为是代理坏了。云上「网卡只有私网、公网走 NAT」
  是常态，这不是边角案例，是默认路径。
- **改法**：`probe_public_ip()` 问四个「回显你的地址」的服务（`1.1.1.1/cdn-cgi/trace`、
  `api.ip.sb`、`ipinfo.io/ip`、`ifconfig.me/ip`），`curl -4 --noproxy '*'`（本机设了
  `http_proxy` 时探测不许走代理）、连接 3s / 总 6s 超时。众数是**手写**的（两层 for 循环数
  出现次数）：其一不引入依赖，其二可以在「已有两家一致」时提前收工 —— 最坏情况 4×6 秒是
  装机路径上不可接受的等待。**并列即视为探不到**：并列说明这台机器可能多出口/ECMP，
  猜哪个都可能错，宁可回去问人。
- **私网判据纯 shell 实现**（`looks_like_ipv4` + `is_private_addr`）：`10/8`、`172.16-31/12`、
  `192.168/16`、`127/8`、`100.64/10`（CGNAT）、`169.254/16`、带冒号按 IPv6 处理、空串。
  不起子进程、不碰 awk —— 老 mawk 的地雷（v1.0.8 教训）一次都不踩。`mtp` 模板里另有一份
  同判据（`doctor`/`status` 独立要用），两处逻辑必须一致，冒烟里两边都验。
- **策略是明确而非静默**：探测失败时 `--yes` 直接 `die` 并给出补救参数（不会悄悄填个内网地址）；
  交互模式明确追问，空回车不放行、两次空回车后同样 `die`。填了内网地址**警告但不拦** ——
  纯内网自用是正当需求，装机的不是你，警告里把后果说清楚即可。逃生门：`--public-host none`
  跳过探测填 `127.0.0.1`（离线/内网机器不该被网络探测卡住安装）。

### `mtp doctor`：一条命令把四件事说清楚

- **动机**：客户端连不上时，人要在机器上自己拼四件事 —— 装没装好、地址填对没、是不是真的没有
  TLS、到 Telegram 的出站通不通 —— 而且大多靠猜。`doctor` 就是把这四件事变成一条命令，
  每一行**打印判据本身**而不是只打印「正常」（样式参考了 mtproxy.sh 的逐项回显，
  它的危险动作一个没借，见文末清单）。
- **七节**：①这台机器（发行版/内核/架构/awk 实现与是否支持区间表达式 —— 这里故意拿区间
  表达式当探针，结果只影响这一行怎么打印，不参与任何判断）；②服务（active/单元/配置权限）；
  ③「无 TLS」的三条证据 —— `tls`（在 `[general.modes]`）、`mask`、`tls_emulation`（在
  `[censorship]`），按 TOML 表定位去读，**裸 grep 会拿错**：`port` 在 `[server]` 与
  `[server.api]` 各有一个就是现成的坑；顺带把 `use_middle_proxy` 的当前值与含义打出来；
  ④接入地址（内网/回环 → 警告并说明后果）、端口在听、`[access.users]` 有没有可用密钥；
  ⑤控制 API（只认 `127.0.0.1`，被改到公网网卡就警告；**关掉了就说「没启用」**，不许对着
  空端口探健康检查）；⑥到 Telegram 的出站（拉官方 `getProxyConfig` 列表 + TCP 探测，默认
  12 个目标，`--tg-all` 全探）；⑦接入信息四行（直接调 `--show-info`，与 `mtp link` 逐字节同源）。
- **只读是承诺，验证方式就得配得上承诺**：跑 doctor 前前后后对配置 `sha256sum` 逐字节比，
  成功路径与报警路径各验一次；除 `/tmp` 下的探测临时文件外不落任何盘。
- **`use_middle_proxy` 的 true/false 都是正常**（装机时按 8888 可达性定的），doctor 只报事实
  与原因、不标「注意」。冒烟第一版把它当故障断言，是自己写错了判据，修的是测试。

### 又一次栽在「管道子 shell 里变量回不来」

初稿把 doctor 的整段输出过 `grep -v | { … }` 的花括号分组「去色」，`warn_line` 的计数在子
shell 里加，末尾结论行永远显示 0 项 —— 与上一轮「管道里读旧值的计数回不来」是同一个坑的第二
次踩。终版直接把这条管道删了：颜色本身有 `[ -t 1 ]` 判据（非 tty 自然无色，v1.0.9 已钉死），
根本不需要去色，计数退回普通变量。教训反过来成立：**先问这段管道是不是必需的，再为它设计
计数器**（临时文件、`command substitution` 都是为此付出的复杂度）。

### 菜单与命令清单

- 菜单加 `6) 自检`；每项后面本来就有一行说明，这轮给未安装的机器把 3/4/5 标上「还没装」——
  与其让人选了吃一句报错，不如在菜单上直接说清楚。提示串跟着改成 `请输入 1-6`（界面文案与
  断言绑死是 v1.0.9 的教训，test-menu 同步更新）。默认项仍随状态：没装 `1`、已装 `5`。
- `mtp` 的帮助、引导菜单尾部的快捷命令行、README 的装后清单都补了 `doctor`。

### 测法（`gj-doctor-smoke.sh`，39 项）

- A/B 两节用 `unshare -rn` 造网：A 节 dummy 网卡只配 `10.30.40.50` 模拟 NAT 云主机（无外网），
  断言内网地址绝不进链接、`--yes` 报错给补救参数、`--public-host none` 可装、pty 里空回车
  两次后 `die` 且不落盘；B 节能出网时探测给出公网地址。C 节真装一套跑 doctor：各节形状、
  只读性（sha256 逐字节）、无 ESC、四行计数。D 节把 `public_host` 改成 `10.9.9.9`、把 API
  改绑 `0.0.0.0`、把 API 关掉，验三种该报警（和恢复后该安静）的形状。E 节验菜单的 `6) 自检`。
- **pty 的 stdin 耗尽不是 EOF**：输入流喂完之后 `read` 永久阻塞，第一次跑把「测试自己饿死」
  误判成「安装器的循环不退出」。正确姿势是把行数喂足（菜单那次 read 也要算），断言
  `rc != 124`（不是被 timeout 杀的）而不是断言 rc=0。
- **嵌套 flock**：专项脚本被总驱动（`gj-retest`）在锁内调用时，子进程的 `flock -n` 对同一把
  锁必然失败 —— 由驱动导出 `MTP_LOCK_HELD=yes` 透传跳过，而不是让专项自己撞墙。
- **DNS 污染要按事实写断言**：这台编译机上 `core.telegram.org` 解析到 `2a03:2880:…:face:b00c…`
  （一眼 Meta 的地址），`getProxyConfig` 必然超时。doctor 在这种机器上的正确行为是**明确警告
  「拿不到官方列表」**而不是假装探得到 —— 所以冒烟对出站那节接受两种正当形状（探测统计行，
  或该警告），结论行则钉「与『注意』行数一致」而不是钉死「没有需要处理的问题」。断言要写
  不变量，不是写某一次运行的快照。
- **本版实测到的程度**：全套重跑 —— 菜单与 `mtp` 173 项（含未装置灰与六项菜单）、缺 iproute2
  降级 41 项、一行安装与任意端口 77 项、部署与限制脚本 75 项、awk 方言 66 项、doctor 专项
  39 项，合计 471 项失败 0；另有逐屏界面自检按 FAIL 计数为 0。oneclick 那套唯一一次 FAIL 是
  测试自己误报：「不含内网地址痕迹」的扫描把 `192\.168\.` 整段当泄露，而 `is_private_addr`
  本来就要合法地写这些段名 —— 改成钉两台真机的**完整**地址后 77/0。教训：泄露扫描要钉具体值，
  不能钉整段 —— 否则功能正确的那天，就是测试变红的那天。

### 二进制来源写准：`3.5.17-15-gdac7aee`

- `git describe` 实测：`dac7aee` 是 tag `3.5.17` 之后第 15 个提交，在官方仓库 `origin/main` 上
  （`git branch -r --contains` 验过）。其中 12 个是文档提交，代码提交是三个已合并的上游 PR：
  #972（客户端 MSS 只切初始响应的开头）、#966（模拟 TLS 内层 content type 字节随机化）、
  #968（TLS 前置 profile 带退避重试）。**本项目未修改任何上游代码。**
- 其中两条名字里带 TLS —— 那是上游的 emulated TLS（可选功能），本项目配置里
  `mask`/`tls_emulation` 均为 false，与「完全无 TLS」的承诺不冲突，但文档必须写到提交号为止，
  不能笼统写「3.5.17 未修改」：那不精确，而且这轮排查教会我们，不精确的 provenance 迟早变成
  别人复核时的死结。
- 为什么不干脆回到 tag `3.5.17` 重编一版：那会让 `dc2516f1…` 这个自 v1.0.0 起公开的哈希作废，
  所有旧 README/文档里的校验值全部失效，为一点措辞精确度不值得。二进制自 v1.0.0 起没动过，
  v1.0.10 变的仍是脚本与文档 —— 复现路径与工具链（rustc 1.100.1，musl static-pie）写进
  README 供人复核。

### 从 mtproxy.sh 借了什么、坚决不借什么

这轮参考了社区常见的 mtproxy 一键脚本，把「借/不借」钉成清单，防止后人顺手抄回来：

- **借了四项**：公网 IP 多源投票（本体内网地址 bug 的正解）；到 Telegram 的连通性自检
  （doctor 的出站节）；菜单逐项说明 + 未安装置灰；装完后的命令清单。共同点：都是**只读或
  只影响本机显示**的东西。
- **坚决不借**（每一项都有具体理由，不是风格洁癖）：
  - fake TLS / 伪装域名 / `ee` 前缀 secret —— 直接违背「完全无 TLS」的立项前提（mtg 就是因为
    `secret.go` 硬要求 `0xee` 首字节被排除的）；
  - `kill -9` 抢端口 —— 装机脚本没有权利杀别人的进程，端口被占就该报错退出（v1.0.1 起如此）；
  - `apt-get update` / `yum update` —— 不是安装器的职责，且在非 Debian/RHEL 系上直接坏；
  - 明文拉取 `proxy-secret` 文件当密钥用且不校验 —— 凭据必须本机生成；供应链上多一个
    「拿回来的文件直接进配置」的环节就多一个投毒面；
  - pid 文件 + 循环守护 —— 有 systemd 就一个管家，双管家互相踩（`Restart=` 与守护循环碰面
    的现场见前面的重启风暴记录）；
  - `rm -rf` 即卸载 —— 卸载分级（`--purge` / `--keep-data`）且会再问一句，默认全删也要有清单；
  - `eval` 拼 curl 输出 —— 注入面，且 `curl | bash` 的既有链路里不需要第二层。



