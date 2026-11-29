


https://github.com/user-attachments/assets/92a0c0ad-92c0-402f-b1e8-c4791b1d7219



# wg-pair

**用一条命令把几台 Linux 服务器连成一个私有内网，并让其中一台作为其他服务器的“出口代理”。**

举个例子：服务器 A 和服务器 B 在不同的机房，你希望 B 上的程序用 A 的 IP 访问外部服务。用 wg-pair：

1. 在 A 上执行一条命令，它会打印出另一条命令；
2. 把打印出的命令复制到 B 上执行；
3. B 拿到代理地址，例如 `socks5://用户名:密码@10.231.7.1:1080`，填进程序的代理设置即可。

代理同时支持 **SOCKS5** 和 **HTTP / HTTPS**，两种协议共用同一个端口。

不需要懂 WireGuard，不需要手写配置文件，也不需要管理密钥。代理只在服务器之间的加密内网里可用，公网上的其他人连不上。

---

## 目录

- [QuickStart：5 分钟上手](#quickstart5-分钟上手)
- [日常使用](#日常使用)
- [常见问题](#常见问题)
- [进阶参考](#进阶参考)

---

## QuickStart：5 分钟上手

### 名词解释

| 名称 | 是什么 | 例子 |
| --- | --- | --- |
| **落地节点**（endpoint） | 提供出口的服务器，流量最终从它出去 | 服务器 A |
| **应用节点** | 运行你的程序、需要使用代理的服务器 | 服务器 B |

一个落地节点可以接很多台应用节点，一台应用节点也可以同时连多个落地节点。

### 准备

- 两台（或更多）**Linux 服务器**，能用 SSH 登录，并且有 **root 权限**。
- 落地节点要有**公网 IP**。
- 如果是 AWS、Google Cloud、Azure 等**云服务器**，先在控制台的“**安全组 / 防火墙**”里给落地节点放行这两个端口：

  | 协议 | 端口 | 用途 |
  | --- | --- | --- |
  | UDP | `51820` | 内网隧道，需要一直开着 |
  | TCP | `51821` | 配对，配对完成后可以关掉 |

  > 服务器系统自带的防火墙（firewalld / ufw / iptables）由脚本自动处理，只有云控制台里的安全组需要你手动设置。代理端口只在加密内网里使用，**不需要**在安全组里放行。

### 第 1 步：在落地节点上执行

用 SSH 登录落地节点。如果登录的不是 root 用户，先执行 `sudo -i` 切换到 root。

然后复制粘贴下面三行：

```bash
command -v curl >/dev/null || (apt-get update -qq && apt-get install -y -qq curl ca-certificates) || dnf install -y -q curl || yum install -y -q curl
curl -fsSL https://raw.githubusercontent.com/tappo-dev/wg-pair/main/install.sh -o install.sh
bash install.sh server
```

> 第一行会在系统没有 curl 时自动装上（精简版系统常见），已经有 curl 时什么也不做。脚本需要的其他组件（WireGuard、Python 等）由第三行自动安装。

等待一两分钟，安装完成后屏幕上会出现类似这样的内容：

```text
配对已开启（Ctrl+C 关闭）。在应用节点以 root 执行：

bash -c 'exec 3<>/dev/tcp/203.0.113.10/51821 && ...' && echo '<sha256>  /tmp/wg-pair.sh' | sha256sum -c --quiet && bash /tmp/wg-pair.sh join 203.0.113.10:51821 Xk3...
```

**复制 `bash -c ...` 开头的整行命令。** 这个窗口不要关，先保持开着。

### 第 2 步：在应用节点上执行

另开一个 SSH 窗口登录应用节点，**以 root 身份**粘贴刚才复制的那一行，回车。

看到类似下面的输出，就说明连接成功了：

```text
已连接 endpoint：node-a（接口 wgp-node-a，本机 WG 地址 10.231.7.2）
SOCKS5 代理：socks5://u8Fk2aQ:Zr9...@10.231.7.1:1080
HTTP 代理：  http://u8Fk2aQ:Zr9...@10.231.7.1:1080
测试：      curl -x socks5h://u8Fk2aQ:Zr9...@10.231.7.1:1080 https://api.ipify.org
```

还有其他应用节点要接入的话，在每一台上都执行同一行命令。

### 第 3 步：验证并关闭配对

1. 在应用节点上执行输出里“测试：”后面的那条命令。如果返回的 IP 是**落地节点的公网 IP**，说明代理可以用了。
2. 回到落地节点的窗口，按 **`Ctrl+C`** 关闭配对。

关闭配对后，已经连上的节点和代理会**继续运行**，服务器重启后也会自动恢复。

### 第 4 步：在程序里使用代理

把第 2 步得到的地址填到程序的代理设置里。SOCKS5 和 HTTP 用的是同一个地址和端口，选程序支持的那种就行：

| 场景 | 写法 |
| --- | --- |
| 程序里的“SOCKS5 代理”或“HTTP 代理”设置 | 主机 `10.231.7.1`，端口 `1080`，再填上用户名和密码 |
| 命令行 / 环境变量（大多数工具认这两个） | `export HTTP_PROXY=http://用户名:密码@10.231.7.1:1080`<br>`export HTTPS_PROXY=http://用户名:密码@10.231.7.1:1080` |
| curl | `curl -x socks5h://用户名:密码@10.231.7.1:1080 https://example.com` |

> 用 SOCKS5 时推荐写 `socks5h://`：`h` 表示域名也交给落地节点解析，避免在应用节点本地泄露 DNS 查询。

**完成！** 🎉

---

## 日常使用

安装后，每台服务器上都可以直接使用 `wg-pair` 命令（需要 root）。

| 我想…… | 在哪台执行 | 命令 |
| --- | --- | --- |
| 查看状态、找回代理地址 | 任意 | `wg-pair status` |
| 再加一台应用节点 | 落地节点 | `wg-pair server`，然后照 [第 2 步](#第-2-步在应用节点上执行) 操作 |
| 查看有哪些节点连了进来 | 落地节点 | `wg-pair peers` |
| 修改代理端口 / 密码 | 落地节点 | `wg-pair set --proxy-port 2080 --proxy-pass 新密码` |
| 让代理只用 IPv4 出站 | 落地节点 | `wg-pair set --ipv4-only on` |
| 踢掉某个节点 | 落地节点 | `wg-pair remove-peer 节点名` |
| 断开与某个落地节点的连接 | 应用节点 | `wg-pair leave 落地节点名` |
| 开启 BBR 提速 | 任意 | `wg-pair bbr on` |
| 彻底卸载 | 任意 | `wg-pair uninstall` |

---

## 常见问题

<details>
<summary><b>这个代理别人能用吗？会不会被扫描到？</b></summary>

不能。代理只监听加密内网里的地址（例如 `10.231.7.1`），而且只接受来自内网的连接，在公网上扫描不到。另外它还需要用户名和密码，这两样都是随机生成的。
</details>

<details>
<summary><b>代理会记录日志吗？会不会把硬盘写满？</b></summary>

不会。代理不记录任何连接、访问地址或来源 IP，正常运行时什么都不写，只有服务启动失败时才会在系统日志里留一条错误信息。
</details>

<details>
<summary><b>目标网站能看到我的应用节点吗？（高匿）</b></summary>

看不到。目标网站只能看到落地节点的 IP。HTTP 代理会去掉 `X-Forwarded-For`、`Via`、`Forwarded`、`X-Real-IP` 和代理认证信息等可能暴露来源的请求头，也不会添加任何新的请求头。

需要注意的两点：

- 用 SOCKS5 时写 `socks5h://`，否则域名会先在应用节点本地解析。
- 如果落地节点同时有 IPv4 和 IPv6，访问部分网站时可能会走 IPv6 出去。想固定用 IPv4 出口，在落地节点上执行 `wg-pair set --ipv4-only on`。
</details>

<details>
<summary><b>装了之后，服务器上所有流量都会走代理吗？</b></summary>

不会。wg-pair 不改服务器的默认路由，只有你主动配置了代理的程序才会经过落地节点，其他流量和原来一样。
</details>

<details>
<summary><b>支持 UDP 吗？</b></summary>

SOCKS5 支持 UDP（UDP ASSOCIATE），程序需要本身支持 SOCKS5 UDP 才能用上。HTTP 代理只能转发 TCP，这是 HTTP 代理协议本身的限制。
</details>

<details>
<summary><b>忘记代理地址和密码了怎么办？</b></summary>

在落地节点或应用节点上执行 `wg-pair status`，代理地址会显示出来。如果在落地节点上用 `wg-pair set` 改过密码，以落地节点显示的为准。
</details>

<details>
<summary><b>以后想再加一台服务器，要重装吗？</b></summary>

不用。在落地节点上再执行一次 `wg-pair server`，它会沿用已有配置，并打印一条新的配对命令。把新命令复制到新服务器上执行就行。

注意：每次开启配对都会生成新的配对密钥，**之前打印的旧命令会失效**。
</details>

<details>
<summary><b>装好之后还能改端口吗？</b></summary>

可以，在落地节点上用 `wg-pair set`：

```bash
wg-pair set --proxy-port 2080         # 改代理端口
wg-pair set --proxy-pass 新密码        # 改代理密码
wg-pair set --wg-port 51830           # 改 WireGuard 隧道端口
```

- 改代理端口或密码后，要把应用程序里的代理地址也改掉。
- 改隧道端口前，**先在云安全组里放行新的 UDP 端口**。在线的应用节点会自动跟着切换，不需要重新配对。
</details>

<details>
<summary><b>应用节点卡住，或者提示“无法通过 WireGuard 连到 endpoint”</b></summary>

基本都是端口没放行。请检查：

1. 云控制台的**安全组**里，落地节点是否放行了 **UDP 51820** 和 **TCP 51821**（注意协议，一个是 UDP，一个是 TCP）；
2. 落地节点上的配对窗口是否还开着，也就是没有按 Ctrl+C，也没有断开 SSH。

如果端口都放行了还是连不上，可能是你所在的网络限制了 WireGuard，见下一条。

改好之后，在应用节点上重新执行配对命令即可。
</details>

<details>
<summary><b>WireGuard 会被网络屏蔽吗？</b></summary>

有可能。WireGuard 的流量特征比较明显，部分网络运营商、企业或学校网络、公共 Wi-Fi 会限速、干扰甚至直接屏蔽 WireGuard 或 UDP 流量。

wg-pair 不做任何流量混淆或伪装。它的用途是快速打通服务器之间的隧道，适合机房、云厂商之间网络正常的场景。如果你的线路有这类限制，wg-pair 可能不适合。
</details>

<details>
<summary><b>提示 “curl: command not found” 或 “sudo: command not found”</b></summary>

精简版系统（部分云厂商的 “lite / minimal” 模板、容器镜像）默认不带 curl 和 sudo。

- 没有 curl：照 [第 1 步](#第-1-步在落地节点上执行) 完整复制三行，第一行会自动装好 curl。
- 没有 sudo：直接用 root 登录执行即可，命令里不需要 sudo。

其余依赖（WireGuard、Python、iproute2、证书等）都由脚本自动安装。应用节点执行的配对命令只用 bash，不需要 curl。
</details>

<details>
<summary><b>安装卡在“更新软件源”，或提示“无法访问系统软件源”</b></summary>

服务器连不上系统软件源（apt 的下载地址）。脚本会先逐个检查软件源，连不上时直接列出是哪一个，不会一直卡着。

最常见的情况是：**HTTPS 能访问，但 HTTP（80 端口）被拦截**，而 Ubuntu / Debian 默认用的是 `http://` 软件源。这时脚本会提示你换成 HTTPS，执行下面这条后重新运行即可：

```bash
sed -i 's#http://#https://#g' /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null
```

如果连 HTTPS 也不通，请检查服务器的网络、DNS 和防火墙，或者把软件源换成服务器能访问的镜像。

另外，新开的云服务器开机后常会自动跑系统更新，占着 apt。脚本会等它结束（最多 10 分钟），并提示正在等待。
</details>

<details>
<summary><b>提示“配对密钥错误，或 endpoint 已重新开启配对”</b></summary>

你用的是旧命令。每次执行 `wg-pair server` 都会换一个新密钥，请复制落地节点上**最新**打印的那一行。
</details>

<details>
<summary><b>提示“时间相差超过 5 分钟”</b></summary>

两台服务器的系统时间对不上。在两台服务器上分别执行下面的命令开启自动对时，然后重试：

```bash
timedatectl set-ntp true
```
</details>

<details>
<summary><b>提示“无法探测公网地址”</b></summary>

落地节点没能自动查到自己的公网 IP。手动指定一下即可：

```bash
sudo bash install.sh server --host 你的公网IP或域名
```
</details>

<details>
<summary><b>提示“当前内核不支持 WireGuard”</b></summary>

有些 VPS 用的是 OpenVZ 或 LXC 虚拟化，这类机器没法创建 WireGuard 网卡，换系统也解决不了。请换一台 **KVM** 虚拟化的服务器，或者升级到 5.6 以上的内核。
</details>

<details>
<summary><b>落地节点的 IP 变了怎么办？</b></summary>

如果配对时用 `--host` 指定的是**域名**，只需要把域名解析改到新 IP。应用节点每 2 分钟检查一次连接，连接断开时会重新解析域名，自动连到新地址。

如果用的是 IP 地址，IP 变了之后需要在落地节点上运行 `wg-pair server`，在应用节点上重新执行配对命令。经常换 IP 的话，建议用域名配对。
</details>

<details>
<summary><b>BBR 是什么？要开吗？</b></summary>

BBR 是 Linux 内核自带的一种拥塞控制算法。在延迟高或者有丢包的长距离线路上，它通常能明显提高速度。

- 开启：`wg-pair bbr on`，或者安装时加 `--bbr` 参数。
- 两端都开效果最好：落地节点影响下载速度，应用节点影响上传速度。
- 它会修改整台服务器的网络设置，所以默认不开。关闭：`wg-pair bbr off`。
- 需要 4.9 以上的内核。
</details>

<details>
<summary><b>不小心关掉了落地节点的 SSH 窗口怎么办？</b></summary>

不影响已经连上的节点，代理也照常运行。只是配对窗口关了，新节点暂时加不进来。需要加新节点时，再执行一次 `wg-pair server` 就行。

如果不想一直开着窗口，可以设定配对窗口自动关闭的时间，例如 30 分钟后关闭：`wg-pair server --timeout 30`。
</details>

<details>
<summary><b>服务器重启或者网络抖动后，要重新配置吗？</b></summary>

不用。隧道和代理都设置了开机自启，代理异常退出会自动重启。应用节点上还有一个每 2 分钟运行一次的检查任务：隧道掉了会自动拉起，落地节点改了端口或换了 IP 也会自动跟上。
</details>

<details>
<summary><b>能同时承载多少连接？</b></summary>

单台落地节点最多同时保持约 30000 个代理连接，空闲超过 15 分钟的连接会被自动清理，断掉的连接大约 2 分钟内会被发现并释放。

代理是用 Python 写的，吞吐量在几百 Mbps 这个量级，满足一般的业务和自用场景。需要跑满千兆以上带宽的话，建议换用 C 或 Go 实现的代理程序。
</details>

<details>
<summary><b>一台应用节点能同时用多个出口吗？</b></summary>

可以。让它分别加入多个落地节点就行，每个落地节点会给出一个不同的代理地址，想走哪个出口就填哪个地址。
</details>

<details>
<summary><b>怎么卸载？会影响服务器上别的东西吗？</b></summary>

执行 `wg-pair uninstall`，会删除 wg-pair 创建的所有服务和配置，包括 BBR 设置（如果是 wg-pair 开启的）。

wg-pair 只会动它自己创建的配置，不会碰你原有的 WireGuard 接口（例如 `wg0`）。卸载时也不删除系统软件包。
</details>

<details>
<summary><b>直接执行网上复制来的命令安全吗？</b></summary>

应用节点执行的那一行命令会先从落地节点下载脚本，再用 sha256 校验内容，校验不通过就不会执行。配对过程中交换的信息全程加密，中间人看不到代理密码，也冒充不了落地节点。

只要这行命令是**你自己从落地节点的 SSH 窗口里复制的**，就是安全的。别人发给你的命令不要直接执行。
</details>

---

## 进阶参考

### 全部命令

| 命令 | 在哪执行 | 作用 |
| --- | --- | --- |
| `wg-pair server [选项]` | 落地节点 | 安装或复用 WireGuard + 代理，并开启配对 |
| `wg-pair join HOST:PORT TOKEN [--name NAME] [--bbr]` | 应用节点 | 与落地节点配对 |
| `wg-pair status` | 任意 | 查看落地节点、各节点、连接、握手和代理地址 |
| `wg-pair peers` | 落地节点 | 列出已加入的节点 |
| `wg-pair set [选项]` | 落地节点 | 修改代理端口、账号、IPv4 出站或 WireGuard 端口 |
| `wg-pair remove-peer NAME` | 落地节点 | 删除节点 |
| `wg-pair leave NAME` | 应用节点 | 删除到指定落地节点的连接 |
| `wg-pair bbr [on\|off\|status]` | 任意 | 开启、关闭或查看 BBR |
| `wg-pair uninstall [-y]` | 任意 | 删除本项目创建的全部服务和配置 |

### `server` 选项

| 选项 | 说明 |
| --- | --- |
| `--host HOST` | 应用节点连接用的公网 IP 或域名（默认自动探测公网 IPv4） |
| `--pair-port PORT` | 配对用的 TCP 端口，默认 `51821` |
| `--timeout MIN` | 配对窗口在 MIN 分钟后自动关闭（默认一直开着，直到按 Ctrl+C） |
| `--no-pair` | 只安装或检查，不开启配对 |
| `--bbr` | 开启 BBR 拥塞控制 |

下面这些选项**只在第一次安装时生效**，之后用 `wg-pair set` 修改：

| 选项 | 说明 |
| --- | --- |
| `--name NAME` | 落地节点名称（默认取主机名） |
| `--wg-port PORT` | WireGuard UDP 端口，默认 `51820` |
| `--proxy-port PORT` | 代理端口，SOCKS5 和 HTTP 共用，默认 `1080`，只监听内网地址 |
| `--proxy-user USER` / `--proxy-pass PASS` | 代理用户名和密码（默认随机生成） |
| `--ipv4-only` | 代理只通过 IPv4 访问目标 |
| `--subnet CIDR` | 内网网段，必须是 `/24`（默认随机选一个 `10.x.y.0/24`） |

`--socks-port` / `--socks-user` / `--socks-pass` 是旧版的参数名，仍然可以使用。

### `set` 选项

| 选项 | 说明 |
| --- | --- |
| `--proxy-port PORT` | 修改代理端口 |
| `--proxy-user USER` / `--proxy-pass PASS` | 修改代理账号 |
| `--ipv4-only on\|off` | 开启或关闭只用 IPv4 出站 |
| `--wg-port PORT` | 修改 WireGuard 端口，在线的应用节点会自动跟着切换 |
| `-y` | 修改 WireGuard 端口时跳过确认 |

修改代理设置会重启代理服务，已有的代理连接会断开。配对窗口开着的时候不能修改。

### 代理的实现

- **一个端口，两种协议**：根据连接的第一个字节自动判断是 SOCKS5 还是 HTTP。
- **SOCKS5**：支持 CONNECT 和 UDP ASSOCIATE，使用用户名和密码认证（RFC 1928 / RFC 1929）。
- **HTTP**：支持 `CONNECT`（HTTPS 以及任意 TCP 连接）和普通 HTTP 请求转发，使用 Basic 认证（`Proxy-Authorization`）。
- **高匿**：HTTP 转发时去掉逐跳头和所有可能暴露来源的头，不添加 `Via` 等头。
- **不记录日志**：不记录任何连接信息，标准输出直接丢弃。
- **资源控制**：
  - 文件句柄上限 65535，最多同时保持 30000 个连接；
  - 握手超时 30 秒，连接目标超时 15 秒，空闲超时 15 分钟；
  - 开启 TCP keepalive，约 2 分钟发现断掉的连接；开启 TCP_NODELAY，降低交互延迟。

### 工作原理

**落地节点**第一次运行 `server` 时会：

1. 安装依赖：`wireguard-tools`、`python3`、`iproute2`、`curl`。包管理器按发行版自动选择 apt / dnf / yum / zypper / pacman。
2. 创建 WireGuard 接口 `wgp-srv`，并随机选一个空闲的 `10.x.y.0/24` 网段。
3. 启动代理服务。服务只监听 WG 地址（如 `10.231.7.1:1080`），以 `nobody` 用户运行。
4. 在系统防火墙里放行 WireGuard 端口，支持 firewalld / ufw / iptables。
5. 在前台开启配对，并打印给应用节点执行的命令。

**应用节点**执行配对命令时会：

1. 只用 bash 从落地节点下载脚本，并用 sha256 校验。应用节点不需要预装 curl。
2. 安装依赖，在本机生成 WireGuard 私钥。私钥不会离开本机。
3. 与落地节点交换公钥、分配地址，并验证隧道可以连通。
4. 安装检查任务 `wg-pair-watchdog.timer`，每 2 分钟运行一次：
   - 隧道掉了就自动拉起；
   - 落地节点改了 WireGuard 端口，就把新端口写入配置；
   - 握手超时，就重新解析落地节点的域名。
5. 打印代理地址。

一台应用节点可以加入多个落地节点。每个落地节点对应一个独立的接口（`wgp-<名称>`），有自己的密钥和代理地址，加入时会检查网段冲突。隧道只路由对端的 WG 地址（`/32`），不改默认路由。

对同一个落地节点重复执行 `join` 是幂等的：复用本机密钥，地址保持不变，不会产生重复的 Peer。

### 安全设计

- **配对密钥不在网络上明文传输。** 请求和响应都用配对密钥派生出的密钥加密，并做 HMAC 认证。请求带时间戳和随机数，可以防止重放。两端系统时间需相差 5 分钟以内。
- **每次 `wg-pair server` 都生成新的配对密钥。** 按 Ctrl+C 后旧密钥立即失效，临时放行的配对端口也会关闭。
- **代理只绑定 WG 内网地址，并且只接受来自 WG 网段的连接。** 服务通过 systemd 的 `BindsTo` 跟随 WG 接口启停，不会回退到公网监听。
- **私钥只在本机生成**，配置文件权限为 `600`。
- **只管理带 `# wg-pair managed` 标记的配置**，不会接管已有的 `wg0` 等接口。
- **不做流量混淆。** WireGuard 流量可以被识别，在限制 WireGuard / UDP 的网络里可能无法使用。

配对走的是普通 HTTP，安全性由上面的消息层加密保证。通过配对端口下发的脚本，由打印命令中的 sha256 校验，因此请通过可信渠道（例如你自己的 SSH 会话）复制这条命令。

### 支持的系统

需要 systemd，以及支持 WireGuard 的内核（5.6+，或已安装 wireguard 内核模块）。

| 发行版 | 说明 |
| --- | --- |
| Ubuntu 20.04+ / Debian 11+ | 开箱即用 |
| CentOS Stream / RHEL / Rocky / Alma 8+ | 自动启用 EPEL |
| CentOS 7 | 自动从 ELRepo 安装 `kmod-wireguard`，需要 Python 3.6（脚本会自动安装） |
| Fedora / openSUSE / Arch | 使用各自的包管理器 |

OpenVZ、LXC 等共享内核的容器通常无法创建 WireGuard 接口，遇到这种情况脚本会给出明确提示。

### 文件位置

| 路径 | 内容 |
| --- | --- |
| `/etc/wireguard/wgp-srv.conf` | 落地节点的 WireGuard 配置（Peer 由配对写入） |
| `/etc/wireguard/wgp-<endpoint>.conf` | 应用节点到各落地节点的连接 |
| `/etc/wg-pair/server.env` | 落地节点参数和代理账号 |
| `/etc/systemd/system/wg-pair-proxy.service` | 代理服务（SOCKS5 + HTTP） |
| `/etc/systemd/system/wg-pair-watchdog.{service,timer}` | 连接检查任务 |
| `/etc/sysctl.d/90-wg-pair-bbr.conf` | BBR 设置（仅在开启 BBR 时存在） |
| `/usr/local/lib/wg-pair/` | 脚本副本和 Python 辅助程序 |
| `/usr/local/bin/wg-pair` | 命令入口（符号链接） |

### 从 0.1.x 升级

在落地节点上用新版脚本执行一次 `wg-pair server`（或 `bash install.sh server --no-pair`）即可：

- 旧的 `wg-pair-socks5` 服务会被替换为 `wg-pair-proxy`，端口和账号不变；
- 已连接的应用节点不需要任何改动，SOCKS5 地址照常可用，同一个地址也可以直接当 HTTP 代理用；
- 应用节点重新配对后，`wg-pair status` 会显示 HTTP 代理地址，检查任务也会装上。

### 开发与测试

```bash
bash -n install.sh
python3 -m unittest discover -s tests -v   # 无需 root，也不修改系统
sudo bash tests/e2e/run.sh                 # Docker 端到端测试：Ubuntu endpoint + Debian/Rocky 客户端
```

单元测试会在本机实际启动代理，覆盖这些场景：SOCKS5 CONNECT 和 UDP、HTTP 转发和 CONNECT、认证失败、请求头清理、连接释放。

端到端测试在容器里运行真实的 WireGuard 和代理，覆盖这些场景：

- 配对：一行命令加入、错误密钥、重复加入保持幂等；
- 代理：SOCKS5 和 HTTP 代理、错误密码、代理不在公网暴露、不写日志；
- 运维：关闭配对后服务保持、WG 重启后自动恢复、`wg-pair set` 改密码和改端口后客户端自动跟随、检查任务；
- 清理：删除节点、卸载。

## 社区

欢迎加入 [LINUX DO](https://linux.do) 社区，一个「新的理想型社区」。

## 许可证

[MIT](LICENSE)
