# 운영 배포

## 흐름

`main` push → GitHub Actions(`.github/workflows/ci.yml`)
1. 백엔드 테스트, 프론트 lint/test/build
2. 이미지 빌드 → GHCR push (`ghcr.io/ar2723/stockgraph-{backend,frontend}:<커밋 SHA>`, `:latest`)
3. 저장소 변수 `DEPLOY_ENABLED=true` 일 때만: 배포 전용 SSH 키로 서버에 접속 → 서버의 `deploy.sh <SHA>` 실행
   - 같은 커밋의 `infra/docker-compose.prod.yml` 을 내려받아 `pull` → `up -d --wait`

```
인터넷 ─443─ 호스트 nginx(TLS) ─127.0.0.1:8090─ frontend(nginx) ─┬─ 정적 파일
                                                                 └─ /api, /actuator → backend:8080 ─ postgres, redis
```

## 보안 설계: 배포 키는 deploy.sh 만 실행할 수 있다

- 이 저장소 전용 ed25519 키를 따로 만든다. 유출되면 이 키만 폐기한다.
- `authorized_keys` 의 `command=` 강제 명령으로, 이 키로 접속하면 어떤 명령을 보내도 `deploy.sh` 만 실행된다. 셸, 포트 포워딩, 파일 복사는 막힌다.
- `deploy.sh` 는 인자로 40자리 커밋 SHA 만 받는다.
- 배포용 리눅스 사용자를 따로 만들지 않은 이유: 배포에 `docker` 그룹 권한이 필요한데, 이 권한은 root 와 같아서 사용자를 나눠도 격리 효과가 거의 없다. 대신 키가 할 수 있는 일을 제한했다.
- 서버 호스트 키는 `DEPLOY_KNOWN_HOSTS` 로 고정한다(`StrictHostKeyChecking=yes`). 중간자 공격을 막는다.

## 서버 최초 설정 (한 번만, 사용자가 실행)

```bash
# 1) 디렉터리, 배포 스크립트, .env
sudo mkdir -p /opt/stockgraph && sudo chown "$USER" /opt/stockgraph
curl -fsSL -o /opt/stockgraph/deploy.sh \
  https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main/infra/deploy.sh
chmod 755 /opt/stockgraph/deploy.sh
cat > /opt/stockgraph/.env <<EOF
DB_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=')
FRONTEND_PORT=8090
EOF
chmod 600 /opt/stockgraph/.env
ss -ltn | grep -q ':8090 ' && echo "8090 사용 중: .env 의 FRONTEND_PORT 변경 필요"

# 2) 배포 전용 키 (서버에서 만들고, 개인키는 GitHub Secrets 에만 넣은 뒤 서버에서 지운다)
ssh-keygen -t ed25519 -N '' -C stockgraph-deploy -f /tmp/stockgraph-deploy
echo "command=\"/opt/stockgraph/deploy.sh\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding $(cat /tmp/stockgraph-deploy.pub)" >> ~/.ssh/authorized_keys
cat /tmp/stockgraph-deploy        # → DEPLOY_SSH_KEY 에 붙여 넣는다
# 붙여 넣은 뒤: rm /tmp/stockgraph-deploy /tmp/stockgraph-deploy.pub
```

## GitHub 설정 (Settings → Secrets and variables → Actions)

| 종류 | 이름 | 값 |
|---|---|---|
| Secret | `DEPLOY_SSH_KEY` | 위에서 만든 개인키 전체 |
| Secret | `DEPLOY_HOST` | 서버 주소(외부에서 접속 가능한 IP 또는 도메인) |
| Secret | `DEPLOY_PORT` | SSH 포트 (22 면 생략 가능) |
| Secret | `DEPLOY_USER` | 서버 사용자 |
| Secret | `DEPLOY_KNOWN_HOSTS` | 로컬에서 `ssh-keyscan -p <포트> <호스트>` 결과 |
| Variable | `DEPLOY_ENABLED` | `true` (이 값을 넣기 전까지는 이미지 push 까지만 한다) |

**GHCR 패키지 공개**: 이미지에 `org.opencontainers.image.source` 라벨이 있어 패키지가 저장소에 연결되고, `GITHUB_TOKEN` 으로 처음 push 될 때 저장소의 공개 설정(public)을 따른다. 따로 바꿀 필요가 없다(2026-12-03 로그인 없이 pull 되는 것 확인). 이미지에는 시크릿이 없으므로 서버에 GHCR 로그인 토큰을 두지 않는다.

## 도메인이 정해지면

1. 호스트 nginx 에 server 블록 추가: `proxy_pass http://127.0.0.1:8090;`, `X-Real-IP`, `X-Forwarded-For`, `X-Forwarded-Proto` 헤더 설정, certbot 으로 TLS 발급, http → https 301
2. `scripts/smoke.sh` 의 `BASE_URL` 기본값에 도메인을 넣는다

## 수동 배포·롤백

```bash
ssh <서버> /opt/stockgraph/deploy.sh <배포할 커밋 SHA>   # 개인 계정으로 접속해서 실행
cat /opt/stockgraph/.deployed                           # 현재 배포된 SHA
docker compose -p stockgraph logs --tail 80 backend
```
