#!/usr/bin/env bash
# 对编译产物做冒烟测试，重点验证「无 TLS」是真的生效，不只是配置写了
set -uo pipefail

BIN=$(ls -1 /opt/telemt-build/artifacts/telemt-*-x86_64-linux-musl-static | head -1)
PORT=18443
APORT=19091

echo "=========== 1. 真正的静态性证据：不该有 PT_INTERP ==========="
printf 'PT_INTERP 段数量: '
readelf -l "$BIN" 2>/dev/null | grep -c INTERP
file "$BIN"

echo "=========== 2. 产物指纹 ==========="
sha256sum "$BIN"; ls -l "$BIN"

echo "=========== 3. 生成测试配置（tls=false）==========="
rm -rf /tmp/smoke; mkdir -p /tmp/smoke
SECRET=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
cat > /tmp/smoke/telemt.toml <<EOF
[general]
use_middle_proxy = true
log_level = "verbose"

[general.modes]
classic = true
secure = true
tls = false

[server]
port = $PORT

[[server.listeners]]
ip = "127.0.0.1"

[server.api]
enabled = true
listen = "127.0.0.1:$APORT"
whitelist = ["127.0.0.1/32", "::1/128"]

[censorship]
mask = false
tls_emulation = false

[access.users]
smoke = "$SECRET"
EOF
echo "测试 secret: $SECRET"

echo "=========== 4. 启动 ==========="
"$BIN" run /tmp/smoke/telemt.toml > /tmp/smoke/run.log 2>&1 &
PID=$!
sleep 8
if kill -0 $PID 2>/dev/null; then echo "进程存活 pid=$PID"; else echo "进程已退出（启动失败）"; fi
echo "--- 启动日志 ---"
tail -25 /tmp/smoke/run.log

echo "=========== 5. 端口是否在监听 ==========="
ss -ltn 2>/dev/null | grep -q ":$PORT " && echo "LISTENING on $PORT" || echo "NOT_LISTENING"

echo "=========== 6. 关键反证：TLS 握手必须失败 ==========="
if printf 'Q' | timeout 8 openssl s_client -connect 127.0.0.1:$PORT >/tmp/smoke/tls.log 2>&1; then
  echo "!!! 不合格：TLS 握手竟然成功，fake TLS 没关掉 !!!"
  grep -Ei 'protocol|cipher|subject' /tmp/smoke/tls.log | head -5
else
  echo "合格：TLS 握手失败，该端口上不存在 TLS 服务"
  grep -Ei 'wrong version|unknown protocol|alert|error' /tmp/smoke/tls.log | head -3
fi

echo "=========== 7. 发 64 字节随机数据模拟客户端首包 ==========="
timeout 6 bash -c "head -c 64 /dev/urandom > /dev/tcp/127.0.0.1/$PORT" 2>/dev/null
echo "发送退出码: $? (0=连接被接受)"

echo "=========== 8. 出网可达 Telegram DC ==========="
for dc in 149.154.167.51 149.154.175.53; do
  if timeout 6 bash -c "echo > /dev/tcp/$dc/443" 2>/dev/null; then echo "OK  $dc:443 可达"; else echo "FAIL $dc:443 不可达"; fi
done

echo "=========== 9. 控制 API / 健康检查 ==========="
"$BIN" healthcheck --mode ready /tmp/smoke/telemt.toml 2>&1; echo "healthcheck_exit=$?"
curl -fsS --max-time 5 "http://127.0.0.1:$APORT/v1/health" 2>&1 || echo "API_FAIL"
echo

echo "=========== 10. 运行日志尾部（看握手/DC 相关记录）==========="
tail -25 /tmp/smoke/run.log

kill $PID 2>/dev/null
sleep 1
echo "=========== 结束 ==========="
