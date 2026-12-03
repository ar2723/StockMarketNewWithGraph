#!/usr/bin/env bash
# 운영 서버 배포 스크립트. 서버의 /opt/stockgraph/deploy.sh 에 한 번 복사해 두고,
# 배포 전용 SSH 키의 authorized_keys 강제 명령(command=)으로만 실행되게 한다(설치: docs/deploy.md).
#
# GitHub Actions 는 `ssh <서버> <커밋 SHA>` 로 접속한다. 강제 명령이 걸려 있으면 그 SHA 는
# SSH_ORIGINAL_COMMAND 로 들어온다. 키가 유출되어도 이 스크립트 말고는 실행할 수 없다.
#   수동 배포·롤백: /opt/stockgraph/deploy.sh <커밋 SHA>
set -euo pipefail

DIR=/opt/stockgraph
REPO=ar2723/StockMarketNewWithGraph
SHA="${1:-${SSH_ORIGINAL_COMMAND:-}}"

# 입력은 커밋 SHA 만 허용한다(셸 주입 방지)
if ! [[ "$SHA" =~ ^[0-9a-f]{40}$ ]]; then
	echo "deploy: 40자리 커밋 SHA 가 필요하다 (받은 값: '${SHA:0:60}')" >&2
	exit 64
fi

cd "$DIR"
exec 9> "$DIR/.deploy.lock"
flock -n 9 || { echo "deploy: 다른 배포가 진행 중이다" >&2; exit 75; }

# compose 파일은 같은 커밋의 것을 쓴다(이미지와 설정이 어긋나지 않게)
curl -fsSL --retry 3 -o docker-compose.prod.yml.new \
	"https://raw.githubusercontent.com/$REPO/$SHA/infra/docker-compose.prod.yml"
mv docker-compose.prod.yml.new docker-compose.prod.yml

compose() { TAG="$SHA" docker compose -p stockgraph -f docker-compose.prod.yml --env-file .env "$@"; }

compose pull --quiet
compose up -d --wait --wait-timeout 180
echo "$SHA" > "$DIR/.deployed"
docker image prune -f --filter "label=org.opencontainers.image.source=https://github.com/$REPO" > /dev/null
echo "deploy: $SHA 배포 완료"
compose ps --format 'table {{.Service}}\t{{.Status}}'
