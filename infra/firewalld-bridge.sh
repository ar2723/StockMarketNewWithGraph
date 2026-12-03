#!/usr/bin/env bash
# StockGraph compose 브리지(br-stockgraph)를 firewalld docker zone 에 등록한다. 미니 PC 에서 한 번 실행.
#   sudo bash firewalld-bridge.sh            # 등록
#   sudo bash firewalld-bridge.sh --undo     # 원복
#
# 배경: firewalld 는 zone 에 없는 인터페이스를 지나는 forward 를 'reject with icmpx admin-prohibited' 로 막는다.
#       docker0 은 Docker 가 docker zone 에 넣지만, snap docker 는 compose 가 만든 브리지를 넣지 못해
#       컨테이너끼리 통신이 막혔다(backend → postgres: NoRouteToHostException, 2026-12-03).
# 주의: firewall-cmd --reload 를 쓰지 않는다. reload 하면 fail2ban 이 런타임에 넣은 차단 규칙이 사라진다.
#       그래서 런타임과 영구 설정에 각각 추가한다.
set -euo pipefail

IFACE=br-stockgraph
ZONE=docker

[ "$(id -u)" = 0 ] || { echo "sudo 로 실행한다" >&2; exit 64; }
firewall-cmd --state >/dev/null 2>&1 || { echo "firewalld 가 실행 중이 아니다. 할 일이 없다." >&2; exit 1; }
firewall-cmd --get-zones | tr ' ' '\n' | grep -qx "$ZONE" || { echo "firewalld 에 '$ZONE' zone 이 없다" >&2; exit 1; }

runtime_has()   { firewall-cmd --zone="$ZONE" --query-interface="$IFACE" >/dev/null 2>&1; }
permanent_has() { firewall-cmd --permanent --zone="$ZONE" --query-interface="$IFACE" >/dev/null 2>&1; }

if [ "${1:-}" = "--undo" ]; then
	runtime_has   && firewall-cmd --zone="$ZONE" --remove-interface="$IFACE" >/dev/null
	permanent_has && firewall-cmd --permanent --zone="$ZONE" --remove-interface="$IFACE" >/dev/null
	echo "원복 완료: $IFACE 를 $ZONE zone 에서 뺐다 (런타임·영구)"
	exit 0
fi

# 다른 zone 에 이미 들어가 있으면 건드리지 않고 멈춘다
cur=$(firewall-cmd --get-zone-of-interface="$IFACE" 2>/dev/null || true)
if [ -n "$cur" ] && [ "$cur" != "$ZONE" ]; then
	echo "$IFACE 가 이미 '$cur' zone 에 있다. 확인 후 직접 정리한다." >&2; exit 1
fi

added_rt=0; added_pm=0
undo() {
	[ "$added_rt" = 1 ] && firewall-cmd --zone="$ZONE" --remove-interface="$IFACE" >/dev/null 2>&1 || true
	[ "$added_pm" = 1 ] && firewall-cmd --permanent --zone="$ZONE" --remove-interface="$IFACE" >/dev/null 2>&1 || true
	echo "실패해서 원복했다" >&2
}
trap undo ERR

runtime_has   || { firewall-cmd --zone="$ZONE" --add-interface="$IFACE" >/dev/null; added_rt=1; }
permanent_has || { firewall-cmd --permanent --zone="$ZONE" --add-interface="$IFACE" >/dev/null; added_pm=1; }

# 검증: 런타임·영구 모두 들어갔는지
runtime_has && permanent_has
trap - ERR

echo "등록 완료: $IFACE → $ZONE zone (런타임·영구, reload 없음)"
echo "$ZONE zone: target=$(firewall-cmd --permanent --zone="$ZONE" --get-target), interfaces=$(firewall-cmd --zone="$ZONE" --list-interfaces)"
echo "fail2ban: $(fail2ban-client status 2>/dev/null | grep 'Jail list' | sed 's/.*Jail list:\s*//' || echo '확인 불가')"
