# mtp-proxy-telemt —— 完全无 TLS 的 MTProxy 部署套件

给 Telegram 用的 MTProxy（MTProto 代理）的一键安装、构建与运维脚本套件，基于上游 [telemt](https://github.com/telemt/telemt)。本项目的定位很窄：**把「一个字节都不含 TLS、连 fake TLS 伪装外观都不要」这种部署做对、做可复现、做可验证**。

> **非官方声明**：本项目不是 Telemt 官方项目，与 Telemt 维护者无任何关系，也不代表他们。"telemt" 名称仅用于描述所部署的上游软件。上游程序受 [TELEMT Public License](docs/UPSTREAM-LICENSE.md) 约束，本项目自带的脚本与文档用 [MIT](LICENSE)。见文末[许可与归属](#许可与归属)。

## 目录

- [它解决什么问题](#它解决什么问题)
- [快速开始](#快速开始)
- [装完之后：`mtp` 快捷命令](#装完之后mtp-快捷命令)
- [安装器的全部选项](#安装器的全部选项)
- [单文件安装器是怎么造出来的](#单文件安装器是怎么造出来的)
- [客户端接入](#客户端接入)
- [几个反直觉但重要的设计决定](#几个反直觉但重要的设计决定)
- [怎么确认「真的没有 TLS」和「真的在转发」](#怎么确认真的没有-tls和真的在转发)
- [使用限制](#使用限制)
- [从源码构建](#从源码构建)
- [发布物校验值](#发布物校验值)
- [排障速查](#排障速查)
- [实测到什么程度 / 没测什么](#实测到什么程度--没测什么)
- [目录结构](#目录结构)
- [许可与归属](#许可与归属)

## 它解决什么问题

MTProxy 生态里绝大多数现成方案默认带 fake TLS：代理端口对外表现得像 TLS 握手，用 `openssl s_client` 一连就能连上，借此躲过 DPI。这个设计很好，但它有个副作用——**你的端口在被动探测下长得像 HTTPS**。

有些场景需要相反的性质：宁可牺牲这层伪装，也不要任何 TLS 外观。这时要的是：

- **Classic 模式**：MTProto 混淆，secret 无前缀
- **Secure 模式**：MTProto 混淆 + 随机包长填充，secret 带 `dd` 前缀
- **`tls = false`**：不启用 fake TLS
- **`mask = false` + `tls_emulation = false`**：关掉"把不认识的连接转发到真网站"的诱饵，以及 TLS 记录仿真 —— 这两项是给 fake TLS 配套的，`tls = false` 时留着只会引入多余的对外 TLS

本仓库把这套配置、部署、验证、加固的全部细节固化成脚本。核心判据是可验证的：在代理端口上执行 `openssl s_client` 必须**握手失败**（报 `unexpected eof while reading` 而不是拿到证书）。

## 快速开始

目标机是 x86_64 Linux（任何发行版，不需要 glibc/musl 运行库、不需要 zlib）。

```bash
curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh | sudo bash
```

一条命令，不需要 cd、不需要预先下载、不需要手工校验：引导器负责取回单文件安装器（约 28MB，内含静态编译好的 telemt，下载过程有进度条）、用同一个 Release 的 `SHA256SUMS.txt` 校验，再交给它。有终端时会先弹一个管理菜单，头部就把「这台机器现在装的是什么」摊开：

```
  mtp-proxy 管理菜单
  实例: telemt（已安装）
  状态: active    开机自启: enabled
  监听: 8443      服务账号: telemt
  ────────────────────────────────────────
  配置: /etc/telemt/telemt.toml
  1) 安装 / 重新配置     改限速/配额/模式也走这里，secret 自动沿用
  2) 卸载                默认连配置与数据一起删，会再问一句
  3) 修改端口            secret 与其它设置不动
  4) 修改 secret         端口与其它设置不动（旧链接作废）
  5) 看接入信息          链接地址 / 服务器 / 端口 / secret
  6) 自检                只读体检：服务/配置/是不是真没有 TLS/地址是否内网/到 Telegram 的出站
  0) 退出                不做任何改动
  ────────────────────────────────────────
  运行状态之类的快捷命令：mtp status、mtp link、mtp doctor、mtp logs
选择 [5]:
```

中括号里是**回车会选中的那一项**：没装过时是 `1`（安装），已装时是 `5`（只看接入信息）—— 已装的情况下手一抖回车不会重写配置、不会重启服务。菜单里输 `?` 重看这份说明。

选 1 之后一路回车即可 —— 每一项中括号里是默认值，直接回车就用默认值。提问按「监听与模式 / 接入凭据 / 客户端地址 / 使用限制 / 控制与自启」分了组。每一项都可以：

- 输 `?` —— 就地打印这一项的说明（这一项是谁在用、填错了会怎样、装完怎么改），不用去翻文档；
- 输 `q` —— 立刻放弃退出，此时一个文件都还没写。

提问收完会打印一份「将写入的配置」摘要，回车按摘要执行，也可以：

- 输 `b` —— 回头只改其中一项（比如只想改端口），改完回到摘要重新确认，其余值原样不动；
- 输 `no` —— 放弃，一个文件都不改。

结束时接入信息固定分四行打印：整条链接用来一键导入，服务器 / 端口 / secret 三行分开是给「只给三个输入框、不认 tg:// 链接」的客户端手填用的：

```
  链接地址  tg://proxy?server=1.2.3.4&port=8443&secret=dd……
  服务器    1.2.3.4
  端口      8443
  secret    dd……
```

颜色和符号（`✓ ✗ ! ·`）只在真正的终端里给：`curl … | bash`、CI 日志、存档里不会有 ANSI 转义码，非 UTF-8 的环境（串口、`LANG=C`）自动退化成 `[ok] [!!] [!] -` 这种 ASCII 标记，不会出乱码。

**重新配置（包括重跑上面那一行命令）会先沿用现有配置的值**：端口、绑定地址、模式、用户名、客户端地址、控制 API 端口、限速/配额，全部以现值作为默认值，屏幕上会先打一行「重新配置，沿用现有配置的：端口 8443 / …」，v1.0.8 及更早只沿用 secret，端口等项会退回 8443/默认档 —— 只重跑一行命令（不带 `--port`）的人等于被换了端口，客户端立刻连不上。想改哪一项就在那一行命令里带上对应参数，带了的以命令行为准。

不想弹菜单（批量、CI、Ansible、脚本里调用）就带 `--yes`：跳过菜单与全部提问，按默认值和命令行参数直接装。标准输入不是终端时会自动切到这个模式，不会卡在提问上。

端口不用问，用 `--port` 直接带；下面这些参数可以任意组合。装完之后想换端口，最省事的是 `mtp port <新端口>`；重跑同一条命令换个数字也一样行 —— 两种做法都不会改 secret，已接入的客户端不受影响：

```bash
# 非交互 + 自定义端口 + 限制（适合批量、CI、Ansible）
curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh \
  | sudo bash -s -- --yes --port 20123 --mode secure --public-host proxy.example.com \
                    --quota-gb 200 --max-ips 5 --down-mbps 30

# 端口换成 443 也行：安装器会自动给 systemd 单元加 CAP_NET_BIND_SERVICE，
# 服务仍以非 root 身份运行，不需要以 root 启动
curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh \
  | sudo bash -s -- --yes --port 443
```

想钉住某个版本（不是 `latest`）—— 注意 `sudo` 后面用 `env`，直接 `sudo VAR=值` 可能被 `env_reset` 吃掉：

```bash
curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh \
  | sudo env TELEMT_TAG=v1.0.2 bash -s -- --yes --port 443
```

想先看看参数再说（不下载任何东西就打印说明）：

```bash
curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh | sudo bash -s -- --help
```

想分两步、先落地再核对（下载与执行之间隔一会儿时建议这样）：

```bash
wget https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install-bundled.sh
sha256sum mtp-proxy-install-bundled.sh          # 与下面「发布物校验值」对照
sudo bash mtp-proxy-install-bundled.sh
```

不想用打包版（从 [Releases](../../releases) 拿裸二进制 `mtp-proxy-telemt-3.5.17-x86_64-linux-musl-static`，或自己编译）：

```bash
# install-telemt.sh 优先用 --binary 指定的，其次用内置负载，最后在同目录找
cp install/install-telemt.sh telemt-3.5.17-x86_64-linux-musl-static /tmp/
sudo bash /tmp/install-telemt.sh --binary /tmp/telemt-3.5.17-x86_64-linux-musl-static
```

它会做：弹菜单（非交互时跳过）→ 环境检查（架构、systemd、静态性）→ 沿用旧配置里已有的值 → 分组收集配置（每项可 `?` 看说明、可 `q` 放弃）→ 打印摘要并确认（可 `b` 只改一项）→ 端口占用预检 → 探测 middle-end 可达性 → 写配置（备份旧配置，失败自动回滚）→ 装二进制（先 `install` 到 `.new` 再 `mv`，避免 `ETXTBSY`）→ 装 systemd 单元（含沙箱加固）→ 生成 `mtp` 快捷命令 → 启动并轮询等待端口监听 → TLS 反验 + 健康检查 → 分四行打印接入信息。

## 装完之后：`mtp` 快捷命令

安装会顺手放一个 `/usr/local/bin/mtp`（不想生成用 `--no-helper`）。它自己不实现任何逻辑：改配置的事全部转给安装时留底的那份安装器正文（`/usr/local/share/mtp/install-telemt.sh`，与仓库里那份逐字节相同，不含 28MB 负载），所以配置文件格式只有一处定义，不会出现两边解析不一致。

| 命令 | 作用 |
|---|---|
| `mtp status` | 状态：active / 开机自启 / 重启次数 / 端口是否在听 / 健康检查（折成一行结论，如 `ok:true（status ok，read_only false，构建 a179409d）`），末尾附四行接入信息 |
| `mtp link` | 只要那四行：链接地址 / 服务器 / 端口 / secret |
| `mtp doctor` | **只读体检**，什么都不改：系统/awk 版本、服务状态、配置里 `tls/mask/tls_emulation` 三条「无 TLS」证据、接入地址是不是内网地址（云主机 NAT 后最容易踩）、控制 API 有没有被改到公网网卡、这台机器到 Telegram 官方目标的 TCP 出站（默认探 12 个，`--tg-all` 全探）。每行都打印判据本身，末尾一句「N 项需要处理」。客户端连不上时先跑这个 |
| `mtp port <新端口>` | 只改端口。secret、限速、配额、模式一律不动；改完重启并确认新端口在听 |
| `mtp secret` | 只换 secret（会先确认一次，旧链接就此作废），端口与限速不动 |
| `mtp logs` | `journalctl -u <服务> -n 50 -f` |
| `mtp start` / `mtp stop` / `mtp restart` / `mtp enable` / `mtp disable` | 就是对应的 systemctl 操作 |
| `mtp uninstall` | 卸载。**默认全删**：单元、二进制、配置（含 secret）、数据目录、服务账号、`mtp` 自己 |
| `mtp uninstall --keep-data` | 只拆服务，保留配置与数据，重装时 secret 照旧 |

几个要点：

- **改端口 / 换 secret 不是"重跑一遍安装"**。安装会按脚本默认值重写限速、配额、模式，而这些往往是当初单独调过的；所以这两个动作只在配置文件里改对应那一行，然后重启并确认监听 —— 起不来就自动把配置还原回改动前那一版（连权限一起按 `0640 root:<服务账号>` 重建，`cp -a` 从备份带回来的 `0600` 会让服务读不到配置，这是实测踩过的）。
- **端口撞车会被挡住**：新端口被别的进程占用、或者跟控制 API 撞上，都会直接报错退出，配置一个字节都不动。低位端口（<1024）会自动补 `CAP_NET_BIND_SERVICE`，挪回高位则收回。
- **多个实例**时用 `-s` 指定（或 `export MTP_SERVICE=…`）：`mtp status -s telemt2`。不给且本机装了多个实例，它会列出实例名让你选，而不是猜一个。
- `mtp` 不带 `status` 之类的命令时不会去装东西：装/重装仍然只用 README 里那一行安装命令（留底那份不含二进制）。
- 卸载在非交互下必须显式表态：`--purge`（连配置数据一起删）或 `--keep-data`（只拆服务），两者都不给就报错退出，避免一个管道命令误删配置里的 secret。


## 安装器的全部选项

下表里的「默认」是**全新安装**时的默认值；如果这台机器上已经有该实例的配置，除了 `--secret` 一族（见 `--new-secret`）之外，这些项都以**现值**为准 —— 重跑一行命令不会把端口、模式、限速改回出厂档。显式带了的参数永远赢过现值。

| 参数 | 默认 | 说明 |
|---|---|---|
| `--port` | `8443` | 监听端口，任意端口都可以。<1024 时会自动给单元加 `CAP_NET_BIND_SERVICE`（服务仍以非 root 运行）。重跑安装器换端口时 secret 自动沿用，已接入的客户端不受影响 |
| `--listen` | `0.0.0.0` | 绑定地址 |
| `--mode` | `secure` | `secure` / `secure+classic` / `classic`，三档都保持 `tls = false` |
| `--user` | `me` | 配置里的用户名（TOML 中的键，仅用于管理，不出现在接入链接里） |
| `--run-user` | = `--service` | 运行服务的系统账号，不存在则新建。默认与服务同名，这样多个实例不会共用账号、互相读得到对方的 secret |
| `--secret` | 随机 | 32 位十六进制。裸 secret；`secure` 模式对外用的链接自动带 `dd` 前缀 |
| `--new-secret` | — | 换一个新 secret。默认行为是**沿用已有配置里的 secret**（重配置只为改端口/限速时不该让客户端链接失效），要主动换才用这个 |
| `--public-host` | `auto` 探测 | 打印进接入链接、客户端真正要连的地址。`auto` 的探测顺序：几个「回显你的地址」服务投票（≥2 家一致即采用）→ 网卡上的公网地址。**网卡地址 ≠ 公网地址**：云上常见网卡只有 `10.x/172.16-31.x/192.168.x`、公网 IP 走 NAT，v1.0.10 起这种机器上绝不会再把内网地址写进链接 —— 探不到公网地址时 `--yes` 直接报错并给出补救参数，交互模式则明确追问（空回车不放行）。`none` = 跳过探测填 `127.0.0.1`（纯内网自用）。填了内网地址不拦但会警告说明后果 |
| `--max-conns` | `8` | 单用户并发 TCP 上限 |
| `--max-ips` | `3` | 同一 secret 允许的不同来源 IP 数 |
| `--quota-gb` / `--quota-period` | `100` / `monthly` | 流量配额与重置日历（`daily`/`weekly`/`monthly`/`none`） |
| `--up-mbps` / `--down-mbps` | `10` / `50` | 限速，`0` = 该方向不限 |
| `--no-limits` | — | 完全不加使用限制 |
| `--api-port` / `--no-api` | `9091` / — | 控制 API 端口（只绑 `127.0.0.1`），`0` 或 `--no-api` 关闭 |
| `--no-systemd` | — | 不装 systemd 单元，用 `setsid` 直接起（`/var/log/telemt.out`） |
| `--prefix` | `/` | 隔离安装到别的前缀（造测试实例用，不动主实例） |
| `--service` | `telemt` | systemd 服务名 |
| `--binary` | 自动定位 | 指定静态二进制；优先级高于内置负载与同目录查找 |
| `--dry-run` | — | 走到"将写入的配置"摘要就停，不落盘、不装 unit |
| `--yes` | — | 非交互，同时**跳过管理菜单**直接按参数安装。标准输入不是终端时会自动切到这个模式，避免 SSH 管道执行卡死 |
| `--no-helper` | — | 不生成 `mtp` 快捷命令与 `/usr/local/share/mtp` 留底 |

四个动作互斥，不给就是安装（给了就不弹菜单，`mtp` 命令内部用的就是它们）：

| 参数 | 说明 |
|---|---|
| `--change-port <端口>` | 只改 `[server] port` 那一行，其余配置原样保留；重启后确认新端口在听，起不来自动回滚 |
| `--rotate-secret` | 只换 `[access.users]` 里那一条 secret（配置里有多条用户时拒绝自动改，让你手工编辑） |
| `--show-info` | 只从现有配置里打印接入信息（链接地址 / 服务器 / 端口 / secret），不改动任何东西 |
| `--uninstall` | 卸载。交互模式会确认一次；非交互必须再带下面两个之一 |
| `--purge` | 配合 `--uninstall`：连配置（含 secret）、数据目录、二进制、服务账号一起删 |
| `--keep-data` | 配合 `--uninstall`：只停服务、删单元与 `mtp`，保留配置、数据、二进制、账号 |

### 一行安装（`mtp-proxy-install.sh`）为什么还要多一层

`curl ... | sudo bash` 直接管道执行时，脚本自身不作为文件存在，那 28MB 负载就**没有任何东西可以校验**。多出来的这一层只做三件事：下到临时目录 → 用同一 Release 的 `SHA256SUMS.txt` 比对 SHA256 → 把标准输入接回 `/dev/tty`（否则引导式提问会读到 EOF 卡住）后交给安装器，退出码原样传回，临时目录无论成功失败都清掉。

要说清这一层保证什么、不保证什么：它挡得住下载截断（28MB 中断是最常见的）、CDN 返回半截文件、Release 里资产与清单不一致；**挡不住能同时替换 `.sh` 和 `SHA256SUMS.txt` 的攻击者** —— 那种情况下唯一的凭据是传输层 TLS。想要更强的保证，就分两步下载，把安装器打印的 SHA256 与 Release 页面上人工显示的值对一次。

它自己也带 `--help` 短路：`--help` 不会先下载 28MB。

失败时它会**自动回滚配置**：有旧配置就还原并重启旧配置；全新安装失败则删掉新配置并 `disable` 服务，不留一个一直重启失败的单元在那儿刷日志。

## 单文件安装器是怎么造出来的

> 下面的命令里 `telemt-3.5.17-x86_64-linux-musl-static` 是**本地构建产物名**（`build/build-telemt.sh` 按 `telemt-<版本>-x86_64-linux-musl-static` 命名），上传到 Release 时才换成带前缀的资产名 —— 内容一字不改，只是文件名不同。

```bash
bash install/pack-install.sh install/install-telemt.sh \
     telemt-3.5.17-x86_64-linux-musl-static mtp-proxy-install-bundled.sh
```

原理：把二进制 `base64 -w 76` 后追加到脚本末尾，每行加 `# ` 前缀（纯注释，所以 `bash -n` 整文件仍可校验），正文在负载前显式 `exit 0`（正常执行永不到达负载）。打包器自检三条：产物过 `bash -n`；解出的负载 SHA256 必须等于原二进制；正文用 `cmp -n` 按字节确认与源脚本一致。任何一条不过就删掉产物不交给你。

安装时脚本自己 `awk` 摘出负载、`base64 -d` 解到 `mktemp`、`trap` 清理。

## 客户端接入

安装完直接用它打印的链接。手工构造：

```
tg://proxy?server=<地址>&port=<端口>&secret=<secret>
https://t.me/proxy?server=<地址>&port=<端口>&secret=<secret>   ← 网页版同参数
```

secret 形式与模式对应：

- `secure`：`dd` + 32 位十六进制，例如 `dd0011...`
- `classic`：裸 32 位十六进制，无前缀
- `secure+classic`：两种都能连

**注意**：如果你只开了 `secure`，那条无前缀的 classic 链接是连不上的 —— 本套件打印链接时只打实际启用的模式，不打做样子的那条。

## 几个反直觉但重要的设计决定

### 1. 为什么默认端口是 8443 而不是 443

既然不做 fake TLS，端口上跑的就是**非 TLS 的高熵流量**。把它放在 443 反而是一个强异常：被动观测者只需发现"443 端口上做的不是 TLS 握手"就能定性。放在 8443 这种高位端口，异常性低得多。端口是任意可改的：`--port` 给什么就用什么，`--api-port` 同理（`0` 关闭控制 API）。换到 443 以下也可以，安装器会给 systemd 单元写 `CAP_NET_BIND_SERVICE` + `AmbientCapabilities=`，服务依旧以非 root 身份运行；实测 443 能监听、`NRestarts=0`，而高位端口的那个单元不含这两行（说明是按需加的，不是一律赋权）。

换端口不用卸载重装：重跑同一条安装命令换数字即可，secret 自动沿用（要换 secret 明确用 `--new-secret`），端口改完旧的立刻释放、新的进入监听，接入链接里的 `port=` 同步更新。反过来，**不带** `--port` 重跑也不会把端口打回 8443 —— 现值就是默认值（v1.0.9 起；更早的版本只沿用 secret，其它项退回出厂档，等于悄悄换端口）。

### 2. `tls = false` 还不够，另外两项也要关

```toml
[general.modes]
tls = false

[censorship]
mask = false            # 不把不认识的连接转发到某个真网站当诱饵
tls_emulation = false   # 不伪造 TLS 记录层外观
```

后两项存在的意义就是 fake TLS。留着它们，"无 TLS"就不成立 —— 代理会对外发出真实的 TLS 记录。

### 3. 为什么默认 Direct 直连 DC，而不是 middle-end

MTProxy 的 middle-end 走 `149.154.x.x:8888`。很多机房出口会静默丢弃这个端口：表现是超时而不是拒绝，于是 telemt 每 900 秒重试一轮 ME 初始化、ME 池全 `alive=0`、日志被 WARN 刷屏，最终还是靠 Direct fallback 在跑。

所以安装器会**逐个候选地址实测 8888**（不能拿单个 IP 外推），全不通就显式写 `use_middle_proxy = false`。

### 4. 限制字段不是 `[access.users]` 的内联字段

这是最容易写错的地方（依据 `src/config/types/access.rs`）：

```toml
# 错误：不会生效，也不报错
[access.users]
me = { max_tcp_conns = 8 }

# 正确：[access] 下的并列 map，键是用户名
[access.user_max_tcp_conns]
me = 8
```

还有两条会导致**启动失败**的硬约束：`user_quota_periods.<user>` 要求该用户存在且有正的 `user_data_quota.<user>`；`UserQuotaPeriod` 是 `#[serde(rename_all = "lowercase")]`，写 `"Monthly"` 会解析失败。

### 5. 含 secret 的配置文件的正确权限是 `0640 root:telemt`

两种常见错法都会出事：

- `0644 root:root` —— 服务能读（所以"看起来正常"），但同机任何账号都能读走你的 secret
- `0640 root:root` —— 服务用户读不到，`Config error: Permission denied (os error 13)`，systemd 反复 `1/FAILURE` 重启

要特别小心 `awk > tmp && mv tmp conf` 这种改写方式：`mv` 换 inode，mode/group 会被重置成默认 `0644 root:root`，把部署时的收紧静默抹掉，而且没有任何表面症状。改配置前先 `stat` 记下、改完还原。备份文件同样含 secret，也要收紧。

## 怎么确认「真的没有 TLS」和「真的在转发」

两个方向都要验，缺一个都可能得出假结论。

**没有 TLS**（顺序很重要：必须等端口已经 `LISTENING` 再测，否则「连接被拒绝」也会让握手失败，那是假阳性）：

```bash
printf 'Q' | openssl s_client -connect 127.0.0.1:8443
# 期望：握手失败，error:0A000126:SSL routines::unexpected eof while reading
# 如果拿到证书 → tls 没关掉，检查 [general.modes] 与 [censorship]
```

**在转发**：不要看连接数，看字节。`ops/tools/traffic-delta.sh` 用 `ss -ti` 的 `bytes_sent` / `bytes_received` 做 15 秒差值，两侧对照：

```
[客户端 <-> 代理 :8443]        发Δ=5694  收Δ= 781
[代理 -> Telegram DC :443]     发Δ= 781  收Δ=5694      ← 交叉精确相等，说明在中转
```

一个技巧性细节：`ss` 过滤器左括号后**必须有空格**（`'( sport = :8443 )'`），写成 `'(sport = :8443)'` 会解析失败；而如果你顺手加了 `2>/dev/null`，就会把解析错误吞成"零连接"的假结论。

**还有第三条**：怀疑"是代理坏了还是网络坏了"时，必须同时测目标服务、对照组、本机资源三类。只测目标服务就把锅甩给程序 —— 这是本项目踩过的真实弯路，见 [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md)。`ops/tools/diag-egress.sh` 和 `flap-monitor.sh` 就是这套流程。

## 使用限制

```bash
sudo bash ops/apply-limits.sh                                    # 默认值
sudo USER_NAME=alice QUOTA_GB=200 PORT=9443 API_PORT=9091 bash ops/apply-limits.sh
```

它会备份 → 按标记截掉上一次写入的段落（可重复运行，不产生 TOML 重复表）→ 追加新限制 → 还原文件权限 → 重启，**90 秒内没进 LISTENING 就自动回滚**。

生效确认要看 API 返回，但**不同限制项在 JSON 里的位置不一样**（这是实测出来的，别只盯 `limits.effective`，限速和配额根本不在那里）：

```bash
curl -s http://127.0.0.1:9091/v1/users | tr ',' '\n' \
  | grep -E 'username|max_tcp_conns|max_unique_ips|data_quota_bytes|quota_period|rate_limit_'
#   "username":"me"
#   "max_tcp_conns":8              ← 顶层：期望值
#   "data_quota_bytes":107374182400 ← 顶层：配额（注意键名带 _bytes，不是 data_quota）
#   "quota_period":"monthly"        ← 顶层
#   "rate_limit_up_bps":10000000    ← 顶层：限速（注意前缀 rate_limit_，不是裸 up_bps）
#   "rate_limit_down_bps":50000000
#   "limits":{"desired":{...},"effective":{"max_tcp_conns":{"value":8,"origin":"user_override"},
#                                        "max_unique_ips":{"value":3,"origin":"user_override"}}}
```

`limits.effective` 目前只覆盖 `max_tcp_conns` 与 `max_unique_ips` 两项；限速和配额以顶层字段为准。`origin: user_override` 表示是用户级覆盖而不是继承全局（全局 `user_max_*_global_each` 默认 `0` = 不限）。

### 限制段的归属约定（两个脚本共用一条标记）

`install/install-telemt.sh` 与 `ops/apply-limits.sh` 都会往配置里写限制段。为了避免两者互相追加出两份表，它们共用同一条标记行：

```toml
# ==== 使用限制（apply-limits） ====
```

`apply-limits.sh` 的幂等做法是"截到标记行为止"再重写，于是：

- 安装器写过的限制段带这条标记 → `apply-limits.sh` 会**替换**它，不会产生重复表
- 你手写的限制段没有标记 → `apply-limits.sh` 会**停手报错**（配置一字未动），而不是追加出第二份 `[access.user_data_quota]`。把标记加在你那段前面，或者删掉你那段让它重新生成

这条约定是被实测逼出来的：早期安装器不写标记，"装完再用 apply-limits 调限制"就会追加出重复表，telemt 直接拒绝启动，现象是 systemd 每 3 秒一轮重启。

### 配置模板为什么不预填限制段

限制表的键是**用户名**，必须与 `[access.users]` 里存在的用户一致。模板若预填 `me = 8` 而你的用户叫 `alice`，telemt 会拒绝启动：

```
Config error: access.user_quota_periods.me requires an existing user with a positive data quota
```

所以模板里的限制段整段注释掉了，要用的时候改好用户名再取消注释，或者直接用 `apply-limits.sh USER_NAME=<你的名字>` 生成。

### 重启前先体检

```bash
sudo bash ops/check-config.sh                    # 默认 /etc/telemt/telemt.toml
sudo bash ops/check-config.sh /etc/telemt/x.toml
```

`FATAL` = 会让 telemt 拒绝启动或违反无 TLS 要求：限制表引用了 `[access.users]` 里不存在的用户、设了配额周期却没有正配额、`classic/secure/tls` 全 false、`[access.users]` 里没有合法 secret、同名表头重复、控制 API 绑在非回环地址、`tls = true`。
`WARN` = 不致命但值得处理：配置被其他用户可读、端口落在低位（尤其 443）、`mask`/`tls_emulation` 开着、`classic` 开着。

`deploy-telemt.sh` 与 `apply-limits.sh` 会在重启前自动跑它，不通过就不重启（`apply-limits.sh` 还会把配置还原回改动前）。这类错误只出现在日志里、现象却是无限重启，先跑体检比猜快。

控制 API 可用的端点（3.5.17 实测）：`/v1/health`、`/v1/health/ready`、`/v1/users`、`/v1/stats/upstreams`。`/metrics`、`/v1/stats`、`/v1/upstreams` 是 404 —— 别按它们判断服务坏了。

## 从源码构建

产物是 `x86_64-unknown-linux-musl` 静态单文件，不依赖 glibc / musl libc / 任何 `.so`，扔 Ubuntu、CentOS、Alpine 都能跑。

```bash
sudo bash build/build-telemt.sh                # 跟默认分支
REF=v3.5.17 sudo bash build-telemt.sh          # 或锁定 release tag，便于复现
```

脚本会装依赖（`build-essential`、`musl-tools`、rustup）、加 musl target、编译，然后用 `file` / `ldd` / `readelf -d` 三重验证静态性 —— **验证不通过就直接失败退出，不把半成品交给你**（`file` 是可选依赖，精简系统上没有就把判断交给 `readelf -d` 查 `NEEDED`，再用 ELF 魔数兜底）。

> telemt 的 `Cargo.toml` 里 `lto = "fat"` + `codegen-units = 1`，在 ≤1GB 内存的机器上容易 OOM。脚本会自动降级成 `lto=thin` 重试，功能一致，体积略大。

已验证的可复现性：同一 commit 删掉 target 全量重编，产物 SHA256 逐字节相同。

## 发布物校验值

对应 Release `v1.0.10`（`latest`）。三个下载文件统一 `mtp-proxy-` 前缀；v1.0.0/v1.0.1 里的文件仍是改名前的旧名，那些下载链接继续有效，哈希按旧名那份算。Release 里同时提供 `SHA256SUMS.txt`（就是这三行），用 `sha256sum -c` 更省事；这里的表是为了让人一眼看出「一行安装脚本」和「单文件安装器」是两个不同的东西，别拿错哈希。裸二进制自 v1.0.0 起未变（上游 `dac7aee` 提交的未修改编译产物，精确来源见「许可与归属」），v1.0.10 变的仍是脚本与文档：修掉「NAT 后的云主机把网卡内网地址写进接入链接」（老机器先跑 `mtp doctor`，它会标出来），新增只读自检 `mtp doctor` 与菜单 `6) 自检`（详见 [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md)）。

注意 `mtp-proxy-install.sh` 在清单里只是为了方便你把三个文件一次核对完，**它不能自证**：清单和它来自同一个地方，那一层的信任起点仍然是 TLS 与仓库权限。真要更强保证，就分两步 —— 先只下载 `mtp-proxy-install-bundled.sh`，把它 SHA256 的前几位与 Release 页面上人工显示的值对一眼。

| 资产 | SHA256 | 字节 |
|---|---|---|
| `mtp-proxy-install.sh`（一行安装引导器） | `081c76adbbc10a1da834e6c14c70be852c90cda9b6609f43ed4aa88a9dc55217` | 9,632 |
| `mtp-proxy-install-bundled.sh`（单文件安装器） | `9e22207f9f7a42fe213e5d9893464aeeb0239c7a6bc36f24d6714d0a1fac1c27` | 29,208,313 |
| `mtp-proxy-telemt-3.5.17-x86_64-linux-musl-static`（裸二进制） | `dc2516f105001b6e0b967e506c70356ecebba6ee9eb688b5342be80d3aeee60d` | 20,994,128 |

校验值随每次发布重算。若你手上的文件哈希与这张表不符，先确认自己下载的是哪个 Release：`latest` 会指向最新版，而旧版本的文件仍可通过 `releases/download/v1.0.0/...` 取到，两者哈希不同。

## 排障速查

| 现象 | 原因与处理 |
|---|---|
| `/v1/health/ready` 报 `ready:true`，但客户端连不上 | `ready` 有缓存成分。用原始 TCP 探测各 DC 的 443 交叉验证（`ops/tools/diag-egress.sh`）。实测出现过 `ready:true` 而四个 DC 原始探测全超时 |
| `ready:false` + `reason:"no_healthy_upstreams"` | 到 Telegram 的出站真的不通。先分清是 Telegram 被针对、整机出网挂、还是本机资源耗尽（`diag-egress.sh` 一次测完三类）。路径恢复后代理与客户端通常自行自愈，不需要干预 |
| `Config error: Permission denied (os error 13)` | 配置权限错，见上面第 5 条 |
| `Config error: access.user_quota_periods.X requires ... positive data quota` 或类似"requires an existing user" | `[access.user_*]` 里的用户名在 `[access.users]` 里不存在，或设了周期却没给正配额。跑 `ops/check-config.sh` 会直接指出是哪张表哪个用户 |
| 启动就 `TOML parse error` / 重复表定义 | 同名表被写进去两次（典型：手写的限制段 + 脚本追加的一段）。`ops/check-config.sh` 会列出重复表头；处理办法见「限制段的归属约定」 |
| systemd 每 3 秒重启一轮（`status=1/FAILURE` 循环） | 几乎都是配置让 telemt 拒绝启动。先 `bash ops/check-config.sh <配置>`，别急着重启 |
| systemd `203/EXEC` 反复重启 | 二进制没装上或路径不对。`ls -l` 确认文件存在且可执行；先 `systemctl stop` 再排查，别让它在 `Restart=on-failure` 里刷日志 |
| ME 池每 900s 刷 WARN | 8888 被过滤，显式 `use_middle_proxy = false` |
| 启动日志出现 "memory reclaim pressure exceeded" + 缓冲预算 ≈ 物理内存 | 小内存机器（1GB 级）上直连模式的缓冲预算与物理内存同量级，导致回收 churn。属性能调优问题，不是故障 |
| 端口上做不出 TLS 握手，但客户端也连不上 | 先确认端口已 `LISTENING`。没监听时的"连接被拒绝"会让 TLS 反验看起来"通过" |
| `mtp status` 显示 `监听: 未知（本机没有 ss/netstat）` | 机器上既没有 `ss` 也没有 `netstat`（Alpine 默认不带 iproute2），脚本不猜「没在听」。装上 iproute2 就有确定答案，或者直接 `curl http://127.0.0.1:<控制API端口>/v1/health` |
| 安装最后打印「本机没有 ss/netstat，端口监听无法确认」 | 这是**告知**不是失败：服务已经是 active，只是脚本没工具证明端口在听，所以没有回滚。要确定答案就装 iproute2 |
| `mtp link` 报「读不出 … 里的 secret」 | v1.0.7 及更早的写法用 awk 区间表达式 `"[0-9a-f]{32}"`，**Debian 12 (bookworm) 自带的 mawk 1.3.4-20200120 不认 `{n}`**，那一行永远匹配不上。v1.0.8 起改成先宽松匹配再判长度，各家 awk 一致；临时办法是先 `apt-get install -y gawk`。注意旧版还有连带后果：读不出旧 secret 时重配置会**静默换一把新的**，客户端链接同时作废 —— 修好 awk 之前别重跑安装命令 |
| 配置里 `[access.users]` 用的是大写十六进制 | 十六进制大小写等价，v1.0.8 起 `mtp` 认大写并在显示时统一小写（v1.0.7 只认小写，会当成读不出） |
| 重跑一行命令后端口 / 限速 / 模式变了 | v1.0.8 及更早只沿用 secret，其余项退回默认档（`8443` / `secure` / 默认限速），所以不带 `--port` 重跑等于换端口。v1.0.9 起这些项都以现值为准，摘要里会先打一行「重新配置，沿用现有配置的：…」。已经在旧版本上被改过的，用 `mtp port <原端口>` 改回来，secret 不受影响 |
| `mtp link` 的链接地址是 `10.x` / `172.16-31.x` / `192.168.x` 这类地址 | 云主机 NAT 后网卡只有私网地址，v1.0.9 及更早会拿 `hostname -I` 兜底把它填进链接 —— 客户端拿到的是无法路由的地址，永远连不上。v1.0.10 起不再这样（探不到公网地址就报错/追问，绝不兜底），`mtp doctor` 也会把这一项标「注意」。补救：重跑那一行安装命令，「客户端地址」填公网 IP 或域名（纯内网自用可 `--public-host none`）；改完客户端里的旧链接也要换 |
| 客户端连不上，不知道从哪儿查 | 先跑 `mtp doctor`（只读，什么都不改）：装没装好、地址是不是内网、是不是真没有 TLS、到 Telegram 的出站通不通，四件事逐条给判据。「拿不到 Telegram 的官方目标列表」多半是这台机器的 DNS/出站问题（实测遇到过 `core.telegram.org` 被解析到明显不对的地址），不代表代理坏了 |
| 菜单/单元里路径长成 `//etc/telemt/telemt.toml` | v1.0.7 及更早把默认前缀 `/` 与路径直接拼接的结果。POSIX 下连续斜杠等于一个，功能不受影响；v1.0.8 起归一化，重装后单元里是干净的单斜杠 |
| `mtp` 报「本机有 N 个实例」 | 本机装了多个实例，它不肯猜。`mtp status -s <服务名>`，或 `export MTP_SERVICE=<服务名>` |
| `mtp` 报「找不到留底的安装器」 | `/usr/local/share/mtp/install-telemt.sh` 被删了（留底不含二进制，所以也别拿它当安装器用）。用 README 那一行安装命令重装，装完会自动补回来 |
| `mtp port` 报「已被别的进程占用」/「与控制 API 撞了」 | 它按约定不动别人的端口，配置一个字节都没改。换一个端口，或先 `--api-port` 把 API 挪开 |
| 换了端口，客户端连不上 | `mtp link` 取新的四行，客户端里的旧端口要改掉；云主机安全组也要放行新端口（`mtp port` 结束时提醒过这一步） |
| `[general.modes]` 三项全 false | 这个端口不接受任何客户端，安装器会检出并报错 |
| `journalctl` 里握手日志有 `proto=Secure tls=false` | 这就是期望状态 |

## 实测到什么程度 / 没测什么

**已实测通过**（真实 Debian 13 机器 + Debian 12 那颗真·老 mawk（用 PATH 垫片顶上 `awk`）+ 真实手机客户端 + 隔离实例回归）：

- 静态单文件在裸环境直接运行，无需任何运行库
- 端到端转发：客户端与 DC 两侧 `ss -ti` 字节差值逐连接交叉相等
- `secure` / `secure+classic` 两档握手与链接可用；TLS 反验稳定失败（`unexpected eof while reading`）
- 安装器的交互模式（含非法输入被拒并重问、`?` 看这一项说明、`q` 中途放弃零改动、摘要处 `b` 只改一项、`no` 取消零改动）、非交互、`--dry-run`、`--help`、单文件自解压、同端口重配置、失败回滚与清理
- **全新服务账号的首次安装路径**（账号不存在 → 建号 → 配置 `0640 root:<账号>` → 服务可读、其他用户不可读 → `active` 且 `NRestarts=0`），以及同一实例重配置
- 跨脚本衔接：安装器装完再跑 `apply-limits.sh` 调整限制，不产生重复表、限制进入 API 回报、配置权限不被改坏；对"没有标记的手写限制段"会拒绝执行且配置一字未动
- `deploy-telemt.sh` 首次部署与重复部署（沿用 secret、不重复写、按模式打印链接）
- `check-config.sh` 的正反两向：正常配置返回 0 且不误报；坏配置返回 1 并逐条指出幽灵用户、缺正配额、`tls = true`、world 可读、重复表头
- 单文件安装器经 Windows ↔ Linux 传输后，内置负载解出 SHA256 与源二进制一致
- 构建可复现（同 commit 重编产物逐字节相同）
- **一行安装**：`curl -fsSL ... | sudo bash` 在真 pty 下跑通（提问仍接回终端，引导式流程不破），SHA256 校验实际生效 —— 把资产截断 1000 字节后引导器非零退出**且不进安装器**，清单里改了资产名会明确报不一致，失败路径同样不留临时目录
- **任意端口**：安装时自定义端口（配置、监听、接入链接三处一致）；同一实例重跑换端口后旧端口立即释放；`--api-port 0` 关控制 API；`--port 443` 低位端口按需加 `CAP_NET_BIND_SERVICE` 且服务非 root 运行
- **重配置不换 secret**：换端口重跑后配置里的 secret 与接入链接逐字节不变；`--new-secret` 才换，且明确警告旧链接失效
- **重配置沿用现有配置（v1.0.9）**：重跑同一行命令（不带 `--port` / `--api-port` / `--quota-gb`）之后，配置里的端口、控制 API 端口、限速与配额、secret 以及接入四行**逐字节不变**；显式带了的参数才赢过现值；`--api-port 0` 关掉 API 的实例重跑不会被重新打开 API；旧配置没开使用限制的，重跑仍然不开（交互里会照问一句，默认 `no`）；配额/限速的字节↔GB、bps↔Mbps 换算不整除时退回默认值重问，不把配置读小
- **管理菜单与 `mtp` 快捷命令**（173 项断言，隔离前缀 + 独立服务名）：菜单在真 pty 下弹出、选项齐全、非法输入要求重输、EOF 取默认不卡死、选 0 与卸载回答 `n` 都零改动；`mtp status`（含 `NRestarts`、端口监听、健康检查、四行信息）、`mtp link` 与安装时逐字节一致、`mtp port` 改完旧端口释放且 secret/限速/配额一字未动、`mtp secret` 换完端口与限速不变、端口被占或与 API 撞车时拒绝且配置一字未动、服务起不来时自动回滚并重建 `0640 root:<账号>`、`--purge` 与 `--keep-data` 两条卸载路径各按约定删/留、非交互不带确认参数时拒绝卸载、多实例时 `-s` 必填且卸载只删自己的实例、最后一个实例卸载才删 `mtp` 与留底目录；静态性自检用动态链接的 ELF 反验（必须报「动态依赖」并拒绝，一个文件都不落盘）。v1.0.9 新增的界面行为同样钉住：菜单头部显示实例/状态/端口/配置路径且默认项随状态变化（已装回车是「看接入信息」）、提问输 `?` 只打这一项的说明、输 `q` 立刻放弃且配置逐字节不变、摘要处 `b` 进入只改一项、改完回答 `no` 仍然零改动、非终端下没有任何 ANSI 转义码、健康检查折成一行结论（不再打印整坨 JSON）
- **客户端地址探测与 `mtp doctor`（v1.0.10，`gj-doctor-smoke.sh` 39 项）**：用 `unshare -rn` 造出「网卡只有私网地址、无外网」的机器，断言内网地址绝不进接入链接、`--yes` 明确报错并给补救参数、`--public-host none` 照样装成（填 `127.0.0.1`）、真 pty 里空回车两次后退出且不落盘；能出网的机器上探测给出的是回显服务一致的公网地址（不是网卡地址）。真装一套后验 doctor：七节各自形状、「无 TLS」三条证据按 TOML 表定位（`tls` 在 `[general.modes]`，`mask`/`tls_emulation` 在 `[censorship]`）、**跑前跑后配置 `sha256` 逐字节相同（成功路径与报警路径各验一次）**、非 tty 输出零 ESC、`public_host` 改内网 / API 改绑 `0.0.0.0` / API 关掉三种该报警的形状与恢复后的安静、菜单 `6) 自检` 在位。出站探测节按**不变量**断言：两种正当形状（探测统计行，或「拿不到官方列表」的明确警告 —— 测试机正撞上 `core.telegram.org` DNS 被解析到明显不对的地址），结论行与「注意」行数一致
- **目标机缺工具时的降级**（`test-noss.sh`：41 项断言。用 `unshare -m` 把 `/usr/bin` 换成一份「少了 `ss` 的软链视图」，模拟 Alpine 那种默认没有 iproute2 的机器，宿主的 `/usr/bin` 一个字节不动）：判定矩阵三态逐格验（在听 / 确定没在听 / 说不准）、没有 `ss` 时改走 `netstat`、再没有就真连一次 TCP、netstat 的端口匹配不被 `20991` 误命中成 `2099`、`netstat` 命中行排在前而后面还慢慢吐几十行时仍认得出在听（这里曾被 `grep -q` 提前关管道引发的 SIGPIPE 判成「没在听」）、只有这种啰嗦 `netstat` 时 `mtp status` 也说「监听: 是」；在这种机器上一次安装**不被误判成启动超时、不回滚**，`mtp status` 显示「未知」而不是「否」，`mtp port` 照样改得动
- **卸载不留空壳**：`--purge` 把 `--prefix` 下剩下的空目录一并收掉，`/opt/x` 整个消失；只拆服务的 `--keep-data` 则一个目录都不多删
- **机器上留底那份安装器与仓库正文整文件逐字节相同**（v1.0.7 起）：不是靠文档解释差额，而是打包器自检 —— 用安装器同一条切法从产物里切回正文，与源脚本 `cmp` 不同就不产出文件；安装后再从装好的实例里取那份副本比 `sha256`，并断言里面没有残留的整行打包标记
- **接入信息四行**：`链接地址` / `服务器` / `端口` / `secret` 各占一行且值与配置一致，`mtp status`、`mtp link`、装完打印三处取同一段代码；`链接地址` 那行与上一版逐字节相同，一键导入不受影响
- **只读命令在非终端下不写 stderr**：`mtp link` 在管道里跑（`ssh 主机 mtp link` 的等价场景）退出 0 且 stderr 一个字节都没有，不再冒「改用默认值」那句假警告
- **awk 各家实现都能读（66 项，`test-awk.sh`）**：把 `awk` 换成 Debian 12 那颗真·`mawk 1.3.4-20200120`（实测不支持区间表达式）之后，全新安装、`mtp link`/`status`、`mtp port`、**重配置沿用旧 secret**、`mtp secret`、`check-config.sh` 的条目计数逐条通过；读不出来时宁可报错保留现场也不换密钥（只有 `--new-secret` 才换）；大写十六进制认得，显示统一小写；`//` 路径归一验到单元 `ExecStart`、`mtp status` 与菜单头部那行；`--prefix /opt/k2/` 这种带尾斜杠的写法也不再产出双斜杠；非交互卸载不带 `--purge`/`--keep-data` 仍按约定拒绝

**未实测**：

- 限制项的**实际拦截动作** —— 触发 `max_unique_ips` 需要 4 个不同来源 IP，触发 `max_tcp_conns` 需要 8 个合法 MTProto 会话，测试环境造不出。已验证到的是配置被正确解析、值出现在 API 回报里（限速与配额在顶层字段，并发与来源 IP 数在 `limits.effective` 且 `origin:user_override`）、服务正常承载既有会话
- 配额累计是否真的在执行 —— `/v1/users` 只暴露配额上限，读不到已用量
- `classic` 单独模式、真实公网 IP 下的长期表现、高并发下的性能边界
- 一行安装引导器在**只有 wget 没有 curl** 的机器上（代码有 wget 分支，但没在摘掉 curl 的环境里验证过）
- `mtp status` 在 `--no-systemd` 装的实例上的显示（代码有"没有 systemd 单元"分支，测试都走 systemd）
- 卸载时服务账号被别的单元共用的那条保留分支（`grep -rl '^User=<账号>'` 命中别的单元就不删账号）——测试里没有制造这种共用
- doctor 的 `--tg-all` 全量目标路径，与「部分可达」的统计形状 —— 测试机到 `core.telegram.org` 的出站被环境挡掉（DNS 被解析到明显不对的地址），实测覆盖的是「拿不到官方列表 → 明确警告」这一形状
- 公网地址探测只在真出网机器的 IPv4 出口上验过（强制 `-4`）；IPv6-only 主机会落到「探不到 → 报错/追问」这条已测分支，但它能否真从 v6 客户端被接入未验证
- 引导器对 Release 里 `mtp-proxy-install.sh` 自身的完整性保护：那一层是 `curl | bash` 的信任起点，只能靠 TLS 与仓库权限，脚本无法自证

详见 [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md) —— 那是一份完整的工作记录，包括走过的弯路和被推翻的结论。

## 目录结构

```
build/build-telemt.sh        构建静态二进制（含静态性三重验证）
mtp-proxy-install.sh         一行安装引导器（下载 + SHA256 校验 + 交回终端）
install/install-telemt.sh    引导式安装器（交互 / 非交互）
install/pack-install.sh      把二进制塞进安装器，产出单文件版
install/deploy-telemt.sh     对已有实例做重部署的窄路径
install/telemt.service       systemd 单元模板（含沙箱加固）
config/telemt.toml.example   配置模板（secure-only、无 TLS、含限制段说明）
ops/apply-limits.sh          加/改使用限制（幂等、带自动回滚）
ops/check-config.sh          配置体检：重启之前查出"会让服务起不来"的问题
ops/tools/*.sh               验证与排障脚本
docs/BUILD-NOTES.md          完整构建与部署记录、被推翻的结论、踩坑汇总
docs/UPSTREAM-LICENSE.md     上游许可原文与合规说明
LICENSE                      本项目脚本与文档（MIT）
```

装完才出现在目标机上、不在仓库里的东西：

```
/usr/local/bin/mtp                       快捷命令（安装器生成，卸载时按标记识别）
/usr/local/share/mtp/install-telemt.sh   留底的安装器正文（不含 28MB 负载）
/usr/local/share/mtp/services            该前缀下的实例清单，供 mtp -s 选择
/etc/telemt/telemt.toml                  配置（0640 root:<服务账号>，含 secret）
/var/lib/telemt                          数据目录（配额/统计）
/etc/systemd/system/telemt.service       systemd 单元
```

## 许可与归属

- **本项目**（本仓库里由本项目作者编写的脚本、配置模板、systemd 单元、文档）：[MIT](LICENSE)。`LICENSE` 保留标准 MIT 全文以便 GitHub 正确识别许可类型，许可范围以本条目为准 —— **不含**上游程序及由它编译出的二进制（那部分受 TELEMT Public License 约束）
- **上游 telemt**（程序本体、由它编译出的二进制）：[TELEMT Public License v3.3](docs/UPSTREAM-LICENSE.md)，原文转录见该文件。上游仓库 <https://github.com/telemt/telemt>；本项目编译用的确切版本是 tag `3.5.17` 之后第 15 个提交 `dac7aee`（即 `3.5.17-15-gdac7aee`：其中 12 个是文档提交，另有 3 个上游自带代码提交 —— 调整客户端 MSS、随机化模拟 TLS 内层 content type、TLS 前置探测退避，**均来自上游官方仓库，本项目未修改任何上游代码**）
- Releases 里的二进制是上述确切提交（`dac7aee`）的未修改编译产物（rustc 1.100.1，musl static-pie），其 SHA256 与构建方法一并公开，便于你复现验证
- 本仓库与本项目名称不表示、也不暗示 Telemt 官方来源或背书

如果你把这个代理用于对外提供服务，请注意上游许可第 7 条：应在服务文档、描述或"关于"页等用户可见处为 Telemt 署名（且不得暗示官方背书）。

## 免责声明

- 代码按"现状"提供，无担保。请自行审阅后再在生产环境使用
- **secret 即访问凭据**：配置文件与备份文件权限保持 `0640`/`600`，别把它贴进 issue 或日志；怀疑泄露就换 secret（客户端重新导入链接即可）
- 使用代理请遵守你所在司法辖区与机房/云服务商的服务条款，责任由使用者自行承担
- 部署完成后建议把 root 登录改为密钥认证，别用密码
