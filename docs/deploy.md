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

## 서버 디렉터리는 ~/stockgraph

서버의 docker 가 snap 패키지라 AppArmor 격리로 홈 밖 경로(`/opt` 등)를 읽지 못한다. `/opt` 에 두었을 때 `couldn't find env file: /var/lib/snapd/void/.env` 로 배포가 실패했다(2026-12-03). 그래서 compose 파일과 `.env` 를 홈 아래에 두고 절대 경로로 넘긴다.

## 보안 설계: 배포 키는 deploy.sh 만 실행할 수 있다

- 이 저장소 전용 ed25519 키를 따로 만든다. 유출되면 이 키만 폐기한다.
- `authorized_keys` 의 `command=` 강제 명령으로, 이 키로 접속하면 어떤 명령을 보내도 `deploy.sh` 만 실행된다. 셸, 포트 포워딩, 파일 복사는 막힌다.
- `deploy.sh` 는 인자로 40자리 커밋 SHA 만 받는다.
- 배포용 리눅스 사용자를 따로 만들지 않은 이유: 배포에 `docker` 그룹 권한이 필요한데, 이 권한은 root 와 같아서 사용자를 나눠도 격리 효과가 거의 없다. 대신 키가 할 수 있는 일을 제한했다.
- 서버 호스트 키는 `DEPLOY_KNOWN_HOSTS` 로 고정한다(`StrictHostKeyChecking=yes`). 중간자 공격을 막는다.

## 서버 최초 설정 (한 번만, 사용자가 실행)

배포에 쓸 일반 사용자(docker 그룹)로 미니 PC 에서 실행한다. 다시 실행해도 안전하다(`.env`, 등록된 키는 건드리지 않는다).

```bash
curl -fsSL -o /tmp/stockgraph-setup.sh https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main/infra/server-setup.sh
bash /tmp/stockgraph-setup.sh --host <외부 주소> [--port <외부 SSH 포트>]
```

`infra/server-setup.sh` 가 하는 일:
1. `~/stockgraph` 생성, `deploy.sh` 설치
2. `.env` 생성: DB 비밀번호 랜덤, 8090 부터 빈 포트를 골라 `FRONTEND_PORT` 로 기록
3. 배포 전용 ed25519 키 생성, `authorized_keys` 에 `command="/home/<사용자>/stockgraph/deploy.sh"`(절대 경로)로 등록
4. 아래 Secrets 값 출력. `DEPLOY_KNOWN_HOSTS` 는 서버의 호스트 공개키로 직접 만든다(네트워크로 받아 오는 `ssh-keyscan` 보다 믿을 수 있다). 개인키는 화면에 한 번 보여 주고 Enter 를 누르면 서버에서 지운다

## firewalld: compose 브리지 등록 (한 번만, 사용자가 sudo 로 실행)

서버는 firewalld 를 쓰고, firewalld 는 zone 에 없는 인터페이스를 지나는 forward 를 `reject with icmpx admin-prohibited` 로 거부한다. `docker0` 은 Docker 가 `docker` zone 에 넣지만, snap docker 는 compose 가 만든 브리지를 넣지 못한다. 그래서 컨테이너끼리 통신이 막혀 backend 가 postgres 에 `NoRouteToHostException` 으로 실패했다(2026-12-03, `net.bridge.bridge-nf-call-iptables=1` 이라 같은 브리지 안 트래픽도 forward 규칙을 탄다).

- compose 네트워크 브리지 이름을 `br-stockgraph` 로 고정하고(`docker-compose.prod.yml`), 이 이름을 `docker` zone 에 등록한다.
- `firewall-cmd --reload` 는 쓰지 않는다. reload 하면 fail2ban 이 런타임에 넣은 차단 규칙이 사라진다. 런타임과 영구 설정에 각각 추가한다.

```bash
curl -fsSL -o /tmp/firewalld-bridge.sh https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main/infra/firewalld-bridge.sh
sudo bash /tmp/firewalld-bridge.sh          # 원복: sudo bash /tmp/firewalld-bridge.sh --undo
```

## GitHub 설정 (Settings → Secrets and variables → Actions)

| 종류 | 이름 | 값 |
|---|---|---|
| Secret | `DEPLOY_SSH_KEY` | 설치 스크립트가 출력한 개인키 전체(BEGIN~END) |
| Secret | `DEPLOY_HOST` | 서버 주소(외부에서 접속 가능한 IP 또는 도메인) |
| Secret | `DEPLOY_PORT` | SSH 포트 (22 면 생략 가능) |
| Secret | `DEPLOY_USER` | 서버 사용자 |
| Secret | `DEPLOY_KNOWN_HOSTS` | 설치 스크립트가 출력한 줄 전체 |
| Variable | `DEPLOY_ENABLED` | `true` (이 값을 넣기 전까지는 이미지 push 까지만 한다) |

**GHCR 패키지 공개**: 이미지에 `org.opencontainers.image.source` 라벨이 있어 패키지가 저장소에 연결되고, `GITHUB_TOKEN` 으로 처음 push 될 때 저장소의 공개 설정(public)을 따른다. 따로 바꿀 필요가 없다(2026-12-03 로그인 없이 pull 되는 것 확인). 이미지에는 시크릿이 없으므로 서버에 GHCR 로그인 토큰을 두지 않는다.

## 도메인: stockgraph.p-e.kr (호스트 nginx + TLS, 한 번만, 사용자가 sudo 로 실행)

DNS 는 `stockgraph.p-e.kr` → 공유기 DDNS 주소(CNAME). `infra/nginx-setup.sh` 가 http server 블록(→ `127.0.0.1:8090`)을 만들고 `nginx -t` 통과 시에만 reload 하며, `certbot --nginx --redirect` 로 인증서와 http → https 301 을 추가한다. 이미 certbot 이 고친 파일은 덮어쓰지 않는다.

```bash
curl -fsSL -o /tmp/nginx-setup.sh https://raw.githubusercontent.com/ar2723/StockMarketNewWithGraph/main/infra/nginx-setup.sh
sudo bash /tmp/nginx-setup.sh --port 8090      # 사이트 끄기: sudo bash /tmp/nginx-setup.sh --undo
```

운영 스모크: `scripts/smoke.sh` (기본 BASE_URL 이 운영 도메인)

- 서버 fail2ban(`nginx-scan`)은 경로에 `actuator` 가 든 요청을 스캔으로 센다(하루 3회면 차단, 반복하면 길어짐). 2026-12-03 스모크를 두 번 돌려 개발 PC IP 가 차단됐다.
- 그래서 `/actuator/health` 만 필터 예외로 두고(서버 `~/security/fail2ban/install-v4-health.sh`, 사용자가 sudo 로 적용), `/actuator/env` 노출 확인은 스모크가 SSH 로 서버 안에서 한다(127.0.0.1 은 차단 예외). SSH 별칭이 없으면 그 항목은 건너뛴다(`SMOKE_SSH` 로 지정).
- 스모크는 한 번에 여러 번 돌리지 않는다.

## 수동 배포·롤백

```bash
gh workflow run ci --ref main                         # 현재 main 을 빌드·배포 (로컬에서)
ssh <서버> ~/stockgraph/deploy.sh <배포할 커밋 SHA>   # 이미 GHCR 에 있는 이미지로 롤백 (개인 계정)
cat ~/stockgraph/.deployed                           # 현재 배포된 SHA
docker compose -p stockgraph logs --tail 80 backend
```
