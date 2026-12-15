#!/bin/bash
# Ubuntu/Debian, systemd, default IPv4 routed through WARP-GO
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
svc=warp-go.service
bin=/usr/local/sbin/warp-kit
dir=/var/lib/warp-kit
unit=/etc/systemd/system/warp-kit
url=https://gitlab.com/fscarmen/warp/-/raw/main/warp-go.sh
die(){ echo "$*" >&2; exit 1; }
google(){
    local code
    code=$(curl -q -4 -s --noproxy '*' --connect-timeout 5 -m 10 -o /dev/null -w '%{http_code}' https://www.google.com/generate_204) && [[ $code == 204 ]]
}
backup(){
    curl -q -4 -fs --noproxy '*' --connect-timeout 5 -m 10 --resolve one.one.one.one:443:1.1.1.1 https://one.one.one.one/cdn-cgi/trace | grep -q '^ip='
}
healthy(){
    rm -f /run/warp-kit.failed "$dir/locked"
    echo 'Google IPv4 正常，已清零'
}
watch(){
    if google; then healthy; return; fi
    if [[ -e $dir/locked ]]; then echo '重启保护生效，等待 Google 恢复'; return; fi
    if [[ ! -e /run/warp-kit.failed ]]; then
        touch /run/warp-kit.failed
        echo '首次失败，下轮复查'
        return
    fi
    rm -f /run/warp-kit.failed
    if backup; then echo '备用 IPv4 正常，请检查 Google 或 DNS，暂不重启'; return; fi
    for i in 1 2; do
        echo "第 $i 次重启 WARP-GO"
        systemctl restart "$svc" || echo '服务重启失败'
        sleep 30
        if google; then healthy; return; fi
        if backup; then echo 'IPv4 已恢复，Google 仍异常，暂不重启'; return; fi
    done
    touch "$dir/locked"
    echo '两次恢复失败，申请重启 VPS，已锁定后续重启'
    sync
    systemctl reboot
}
setup(){
    if ! command -v curl >/dev/null; then
        apt-get update
        apt-get install -y curl ca-certificates
    fi
    if ! systemctl cat "$svc" >/dev/null 2>&1; then
        [[ -t 0 ]] || die '请在交互式 SSH 终端运行'
        [[ ! -e /opt/warp-go/warp.conf ]] || die '发现残留配置但找不到服务，请先检查 /opt/warp-go'
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        echo "下载原版安装菜单 $url"
        curl -q -fLsS --proto '=https' --proto-redir '=https' --retry 2 --max-time 90 "$url" -o "$tmp/warp-go.sh"
        bash -n "$tmp/warp-go.sh"
        echo '请选择全局 IPv4 出口，安装完成后退出菜单，勿关闭 SSH。'
        (cd "$tmp" && bash warp-go.sh) || echo '原版菜单返回非零，正在核对服务'
        systemctl daemon-reload
        systemctl cat "$svc" >/dev/null 2>&1 || die '未安装成功或取消安装，未启用自动修复'
    else
        echo '已有 WARP-GO，跳过原版安装'
    fi
    systemctl enable --now "$svc"
    systemctl is-active --quiet "$svc" || die 'WARP-GO 未运行'
    if ! google; then
        sleep 10
        google || die 'Google IPv4 基线检测失败，未部署新任务。请检查 WARP 和 DNS。'
    fi
    install -d -m 700 "$dir"
    install -d /usr/local/sbin
    if [[ ! $0 -ef $bin ]]; then install -m 755 "$0" "$bin"; fi
    cat > "$unit.service" <<'SERVICE'
[Unit]
Description=Check Google IPv4 and recover WARP-GO
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/warp-kit watch
TimeoutStartSec=10min
SERVICE
    cat > "$unit.timer" <<'TIMER'
[Unit]
Description=Check WARP every three minutes
[Timer]
OnBootSec=3min
OnUnitActiveSec=3min
AccuracySec=1s
[Install]
WantedBy=timers.target
TIMER
    systemctl daemon-reload
    # Only migrate exact jobs from the previous versions.
    for name in google-watchdog warp-watchdog daily-reboot; do
        f=/etc/cron.d/$name
        [[ -f $f ]] || continue
        expected="*/3 * * * * root /usr/local/bin/$name.sh"
        if [[ $name == daily-reboot ]]; then expected='0 7 * * * root /sbin/reboot'; fi
        [[ $(cat "$f") == "$expected" ]] || die "发现自定义任务 $f，保留原文件，请检查是否冲突"
    done
    systemctl enable --now warp-kit.timer
    for name in google-watchdog warp-watchdog daily-reboot; do
        f=/etc/cron.d/$name
        if [[ -f $f ]]; then mv "$f" "$dir/$name.bak"; fi
    done
    echo '已启用自动修复，连续故障可能重启整台 VPS。查看状态请运行 warp-kit status'
}
[[ $EUID == 0 && -d /run/systemd/system && -f /etc/debian_version ]] || die '请使用 Ubuntu/Debian systemd 环境的 root 用户'
case ${1:-install} in
 install) setup ;;
 watch) watch ;;
 status) systemctl is-active "$svc" warp-kit.timer || true
         systemctl list-timers --all warp-kit.timer --no-pager
         if google; then echo 'Google IPv4 正常'; else echo 'Google IPv4 异常'; fi
         if [[ -e $dir/locked ]]; then echo '重启保护生效'; fi ;;
 logs) journalctl -u warp-kit.service -n 40 --no-pager ;;
 stop) systemctl disable --now warp-kit.timer; systemctl stop warp-kit.service ;;
 start) systemctl enable --now warp-kit.timer ;;
 *) die '用法 warp-kit [install|status|logs|stop|start]' ;;
esac
