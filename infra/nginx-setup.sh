#!/usr/bin/env bash
# 호스트 nginx 에 StockGraph 도메인을 연결하고 Let's Encrypt 인증서를 발급한다. 미니 PC 에서 한 번 실행.
#   sudo bash nginx-setup.sh [--port 8090]     # --port: ~/stockgraph/.env 의 FRONTEND_PORT
#   sudo bash nginx-setup.sh --undo            # 사이트 비활성화(인증서는 남긴다)
#
# - http server 블록을 만들고 nginx -t 통과 시에만 reload 한다. 실패하면 원복한다.
# - TLS 와 http → https 301 은 certbot --nginx 가 같은 파일에 추가한다.
# - 이미 certbot 이 고친 파일이 있으면 덮어쓰지 않는다(인증서 설정 보존).
set -euo pipefail

DOMAIN=stockgraph.p-e.kr
PORT=8090
AVAIL=/etc/nginx/sites-available/$DOMAIN
ENABLED=/etc/nginx/sites-enabled/$DOMAIN

while [ $# -gt 0 ]; do
	case "$1" in
		--port) PORT="${2:-}"; shift 2 ;;
		--undo) rm -f "$ENABLED"; nginx -t && systemctl reload nginx; echo "비활성화 완료: $ENABLED 제거 (설정 파일·인증서는 남김)"; exit 0 ;;
		*) echo "알 수 없는 인자: $1" >&2; exit 64 ;;
	esac
done

[ "$(id -u)" = 0 ] || { echo "sudo 로 실행한다" >&2; exit 64; }
command -v nginx >/dev/null || { echo "nginx 가 없다" >&2; exit 1; }
command -v certbot >/dev/null || { echo "certbot 이 없다" >&2; exit 1; }
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "--port 는 숫자" >&2; exit 64; }
curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$PORT/" || { echo "127.0.0.1:$PORT 에서 StockGraph 가 응답하지 않는다. 배포와 포트를 확인한다." >&2; exit 1; }

# 1. http server 블록
if [ -f "$AVAIL" ] && grep -q 'managed by Certbot' "$AVAIL"; then
	echo "1. $AVAIL 은 이미 certbot 이 고친 파일이다. 그대로 둔다."
else
	BACKUP=""
	[ -f "$AVAIL" ] && { BACKUP="$AVAIL.bak.$(date +%Y%m%d%H%M%S)"; cp -p "$AVAIL" "$BACKUP"; }
	WAS_ENABLED=0; [ -e "$ENABLED" ] && WAS_ENABLED=1
	cat > "$AVAIL" <<EOF
# StockGraph (저장소 infra/nginx-setup.sh 가 생성). TLS 블록은 certbot 이 추가한다.
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    server_tokens off;
    client_max_body_size 1m;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 30s;
    }
}
EOF
	ln -sf "$AVAIL" "$ENABLED"
	if ! out=$(nginx -t 2>&1); then
		echo "$out" | tail -3 >&2
		echo "nginx -t 실패. 원복한다." >&2
		if [ -n "$BACKUP" ]; then mv "$BACKUP" "$AVAIL"; else rm -f "$AVAIL"; fi
		[ "$WAS_ENABLED" = 1 ] || rm -f "$ENABLED"
		exit 1
	fi
	systemctl reload nginx
	echo "1. http server 블록 적용 완료 (→ 127.0.0.1:$PORT)"
fi

# 2. 인증서 + https 리다이렉트
if certbot certificates -d "$DOMAIN" 2>/dev/null | grep -q "Domains: .*$DOMAIN" && grep -q 'managed by Certbot' "$AVAIL"; then
	echo "2. 인증서와 TLS 설정이 이미 있다. 건너뛴다."
else
	echo "2. 인증서 발급 (certbot --nginx)"
	if ! certbot --nginx -d "$DOMAIN" --redirect --non-interactive --agree-tos --keep-until-expiring; then
		echo "certbot 실패. http 블록은 남아 있다. 위 오류를 확인한다(80 포트 포워딩, DNS)." >&2
		exit 1
	fi
fi

# 3. 확인
echo "3. 확인"
echo "  http  → $(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 "http://$DOMAIN/")"
echo "  https → $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$DOMAIN/actuator/health")"
echo "완료. 기대값: http 301 https://$DOMAIN/, https 200"
