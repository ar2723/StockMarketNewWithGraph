#!/usr/bin/env bash
# StockGraph 운영 서버 최초 설정 (미니 PC 에서 한 번 실행). 다시 실행해도 안전하다(있는 것은 건너뛴다).
#
#   curl -fsSL -o /tmp/stockgraph-setup.sh https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main/infra/server-setup.sh
#   bash /tmp/stockgraph-setup.sh --host <GitHub Actions 가 접속할 외부 주소> [--port <외부 SSH 포트>]
#
# 하는 일
#   1. ~/stockgraph 생성, deploy.sh 설치(항상 최신으로 갱신)
#      홈 아래에 두는 이유: 서버 docker 가 snap 이라 /opt 등 홈 밖 경로를 읽지 못한다.
#      예전 위치(/opt/stockgraph)에 설치돼 있으면 .env 를 옮기고 키의 강제 명령 경로도 바꾼다.
#   2. .env 생성(DB 비밀번호 랜덤, 빈 포트 자동 선택). 이미 있으면 건드리지 않는다
#   3. 배포 전용 SSH 키 생성 → authorized_keys 에 deploy.sh 강제 명령으로 등록
#   4. GitHub Secrets 에 넣을 값 출력. 개인키는 화면에만 보여 주고 Enter 를 누르면 서버에서 지운다
# 배포 사용자는 이 스크립트를 실행한 사용자다(docker 를 sudo 없이 쓸 수 있어야 한다).
set -euo pipefail

DIR="$HOME/stockgraph"
OLD_DIR=/opt/stockgraph
RAW=https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main
KEY_COMMENT=stockgraph-deploy
HOST=""; PORT=""

while [ $# -gt 0 ]; do
	case "$1" in
		--host) HOST="${2:-}"; shift 2 ;;
		--port) PORT="${2:-}"; shift 2 ;;
		*) echo "알 수 없는 인자: $1" >&2; exit 64 ;;
	esac
done
[ -n "$HOST" ] || { echo "--host <외부 주소> 가 필요하다 (Bookmate 배포에 쓰는 주소와 같으면 된다)" >&2; exit 64; }
[ "$(id -u)" != 0 ] || { echo "root 가 아니라 배포에 쓸 일반 사용자로 실행한다" >&2; exit 64; }

step() { printf '\n== %s\n' "$1"; }

# 0. 사전 점검
step "0. 사전 점검"
for c in docker curl flock ssh-keygen openssl ss; do
	command -v "$c" >/dev/null || { echo "명령 없음: $c" >&2; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "$USER 가 sudo 없이 docker 를 쓸 수 없다. 'sudo usermod -aG docker $USER' 후 다시 로그인" >&2; exit 1; }
docker compose version >/dev/null || { echo "docker compose 플러그인이 없다" >&2; exit 1; }
if [ -z "$PORT" ]; then
	PORT=$(awk 'tolower($1)=="port"{print $2; exit}' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true)
	PORT="${PORT:-22}"
	echo "SSH 포트: $PORT (sshd_config 기준. 공유기에서 다른 외부 포트로 넘긴다면 --port 로 지정)"
fi
echo "OK"

# 1. 디렉터리와 deploy.sh
step "1. $DIR, deploy.sh"
mkdir -p "$DIR"
if [ -f "$OLD_DIR/.env" ] && [ ! -f "$DIR/.env" ]; then
	cp -p "$OLD_DIR/.env" "$DIR/.env"
	echo "예전 위치의 .env 를 옮겼다. $OLD_DIR 는 확인 후 직접 지운다: sudo rm -r $OLD_DIR"
fi
curl -fsSL --retry 3 -o "$DIR/deploy.sh.new" "$RAW/infra/deploy.sh"
chmod 755 "$DIR/deploy.sh.new" && mv "$DIR/deploy.sh.new" "$DIR/deploy.sh"
echo "deploy.sh 설치 완료"

# 2. .env
step "2. .env"
if [ -f "$DIR/.env" ]; then
	echo "이미 있다. 그대로 둔다: $DIR/.env"
else
	FRONTEND_PORT=8090
	while ss -ltnH "sport = :$FRONTEND_PORT" | grep -q .; do FRONTEND_PORT=$((FRONTEND_PORT+1)); done
	umask 077
	cat > "$DIR/.env" <<-EOF
		DB_PASSWORD=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 32)
		FRONTEND_PORT=$FRONTEND_PORT
	EOF
	umask 022
	echo "생성 완료. FRONTEND_PORT=$FRONTEND_PORT (호스트 nginx 의 proxy_pass 에 쓴다)"
fi

# 3. 배포 전용 키
step "3. 배포 전용 SSH 키"
AUTH=~/.ssh/authorized_keys
mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch "$AUTH" && chmod 600 "$AUTH"
PRIV=""
if grep -q " $KEY_COMMENT\$" "$AUTH"; then
	if grep " $KEY_COMMENT\$" "$AUTH" | grep -q "command=\"$OLD_DIR/deploy.sh\""; then
		cp -p "$AUTH" "$AUTH.bak.$(date +%Y%m%d%H%M%S)"
		sed -i "/ $KEY_COMMENT\$/ s|command=\"$OLD_DIR/deploy.sh\"|command=\"$DIR/deploy.sh\"|" "$AUTH"
		echo "등록된 키의 강제 명령 경로를 $DIR/deploy.sh 로 바꿨다 (백업: $AUTH.bak.*)"
	fi
	echo "이미 등록된 키가 있다. 새로 만들지 않는다."
	echo "키를 바꾸려면 $AUTH 에서 '$KEY_COMMENT' 줄을 지우고 다시 실행한다."
else
	TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
	ssh-keygen -q -t ed25519 -N '' -C "$KEY_COMMENT" -f "$TMP/key"
	echo "command=\"$DIR/deploy.sh\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding $(cat "$TMP/key.pub")" >> "$AUTH"
	PRIV="$TMP/key"
	echo "authorized_keys 에 등록 완료 (이 키로는 deploy.sh 만 실행된다)"
fi

# 4. GitHub Secrets 값
step "4. GitHub → Settings → Secrets and variables → Actions"
if [ "$PORT" = 22 ]; then KH_HOST="$HOST"; else KH_HOST="[$HOST]:$PORT"; fi
echo "Secret   DEPLOY_HOST        = $HOST"
echo "Secret   DEPLOY_PORT        = $PORT"
echo "Secret   DEPLOY_USER        = $USER"
echo "Secret   DEPLOY_KNOWN_HOSTS = (아래 줄 전체)"
for f in /etc/ssh/ssh_host_*_key.pub; do
	awk -v h="$KH_HOST" '{print h, $1, $2}' "$f"
done
echo "Variable DEPLOY_ENABLED     = true   (Secrets 를 다 넣은 뒤 마지막에)"

if [ -n "$PRIV" ]; then
	echo
	echo "Secret   DEPLOY_SSH_KEY     = (아래 BEGIN~END 줄까지 전체)"
	cat "$PRIV"
	echo
	read -r -p "DEPLOY_SSH_KEY 에 붙여 넣었으면 Enter (서버의 개인키를 지운다) " _ < /dev/tty
	rm -rf "$TMP"; trap - EXIT
	echo "개인키 삭제 완료. 이제 이 키는 GitHub Secrets 에만 있다."
fi

step "완료"
echo "Secrets·Variable 등록 후 Actions 에서 ci 워크플로를 다시 실행(Re-run)하면 첫 배포가 된다."
echo "배포 확인: cat $DIR/.deployed; docker compose -p stockgraph ps"
