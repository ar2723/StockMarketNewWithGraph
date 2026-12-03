# 첫 운영 배포: SSH 포트, snap docker, firewalld (2026-12-03)

GitHub Actions → GHCR → SSH 배포를 처음 켰을 때 deploy 잡이 세 번 실패했다. 원인은 모두 앱 코드가 아니라 배포 대상 서버(Bookmate 와 같이 쓰는 미니 PC)의 환경이었다.

## 역할

| 구분 | 내용 |
|---|---|
| 사용자 | 배포 키를 보안 목적으로 분리해야 하는지 문제 제기, 도메인 `stockgraph.p-e.kr` 발급, 서버에서 설치·방화벽·nginx 스크립트 실행(sudo), GitHub Secrets 등록과 포트 정정, 진단 명령 실행 후 결과 전달, GHCR 패키지가 이미 공개 상태인 것을 발견, 최종 화면 확인 |
| AI(Claude Code) | Dockerfile·운영 compose·워크플로·서버 스크립트 작성, 실패 로그와 사용자가 전달한 진단 결과로 원인 분석, 수정 구현, 로컬 compose 검증과 운영 스모크 실행, 문서화 |

서버 접속이 필요한 확인과 sudo 작업은 모두 사용자가 직접 실행했다.

## 1. SSH 접속 직후 끊김

**증상**: deploy 잡에서 `Connection closed by <서버 IP> port ***`, exit 255. 접속 1초 만에 끝남.

**판단**: 키 문제면 `Permission denied (publickey)`, 호스트 키 문제면 `Host key verification failed` 가 나와야 한다. 인증 전에 끊겼으므로 접속 대상 자체를 의심했다. fail2ban 차단 기록에는 GitHub 러너 IP 가 없었다.

**원인**: 이 서버는 공유기에서 22 가 아닌 별도 외부 포트로 SSH 를 넘기는데 `DEPLOY_PORT` 와 `DEPLOY_KNOWN_HOSTS` 가 22 기준으로 들어갔다. 설치 스크립트가 `--port` 를 생략하면 sshd 설정의 포트(22)를 출력하는데, 공유기 포트포워딩으로 외부 포트가 다르다는 점이 빠졌다.

**해결**: `DEPLOY_PORT` 를 실제 외부 포트로, known_hosts 를 `[호스트]:<포트> ...` 형식으로 정정(사용자).

## 2. `couldn't find env file: /var/lib/snapd/void/.env`

**증상**: SSH 와 `deploy.sh` 실행은 성공, `docker compose --env-file .env` 에서 실패.

**원인**: 서버 docker 가 **snap** 패키지다. snap 은 AppArmor 격리로 홈 밖 경로(`/opt/stockgraph`)에 접근하지 못하고, 작업 디렉터리를 `/var/lib/snapd/void` 로 바꾼다. 상대 경로 `.env` 가 그 안에서 찾아졌다.

**해결**: 배포 디렉터리를 `~/stockgraph` 로 옮기고 compose 파일과 `.env` 를 절대 경로로 넘긴다. 설치 스크립트가 예전 위치의 `.env` 를 옮기고, `authorized_keys` 강제 명령 경로도 바꾸게 했다(백업 후).

## 3. backend → postgres `NoRouteToHostException`

**증상**: postgres·redis 는 healthy, backend 가 Flyway 접속 단계에서 `java.net.NoRouteToHostException: Host is unreachable` 로 재시작을 반복. 헬스체크 기준(최소 2분)보다 빨리 실패해 "느린 기동"이 아니라 "기동 직후 종료"로 봤다.

**좁혀 간 순서**
1. `UnknownHostException` 이 아니므로 이름 해석은 성공 → 네트워크 경로 문제
2. redis 컨테이너에서 `nc -z postgres 5432` 실패(`nc=1`) → 앱이 아니라 컨테이너 간 통신이 막힘 확정
3. `ip route`: 172.18 대역은 compose 브리지 하나뿐 → 경로 충돌 아님
4. iptables `DOCKER-FORWARD` 는 브리지 트래픽을 ACCEPT → Docker 규칙은 정상
5. `nft list ruleset`: `table inet firewalld` 의 forward 체인 끝에 `reject with icmpx admin-prohibited` → 원인

**원인**: 서버는 **firewalld** 를 쓰고, zone 에 없는 인터페이스를 지나는 forward 를 거부한다. `docker0` 은 Docker 가 `docker` zone 에 넣지만, snap docker 는 compose 가 만든 브리지(`br-<무작위>`)를 넣지 못했다. `net.bridge.bridge-nf-call-iptables=1` 이라 같은 브리지 안의 트래픽도 이 규칙을 탄다. Java 는 ICMP admin-prohibited 를 `No route to host` 로 보여 준다. Bookmate 는 컨테이너 간 통신을 쓰지 않아 지금까지 드러나지 않았다.

**해결**
- compose 네트워크 브리지 이름을 `br-stockgraph` 로 고정(무작위 이름에는 규칙을 걸 수 없다)
- `infra/firewalld-bridge.sh` 로 `docker` zone 에 등록. **`firewall-cmd --reload` 는 쓰지 않는다**: reload 하면 fail2ban 이 런타임에 넣은 차단 규칙이 사라진다. 런타임과 영구 설정에 각각 추가했다.
- 방화벽 등록 전에 자동 배포가 돌지 않도록 해당 커밋은 `[skip ci]` 로 올리고, 등록 후 `workflow_dispatch` 로 배포했다(이때 수동 배포 경로를 워크플로에 추가).

## 결과

- 2026-12-03 `https://stockgraph.p-e.kr` 운영 시작, 운영 스모크 6/6 통과, BTC 3년치(일봉 1,097개) 수집
- 서버 제약은 `docs/deploy.md` 에 반영

## 배운 점

- 공유 서버에 배포할 때는 앱보다 **서버의 패키징 방식(snap)과 방화벽 구성**을 먼저 확인한다. 로컬 Docker Desktop 에서는 셋 다 재현되지 않았다.
- 오류 메시지의 종류로 계층을 나눈다: 인증 전 끊김(네트워크·포트) / 파일 없음(격리) / 이름 해석 성공 + unreachable(방화벽).
- 서버 sudo 작업은 사전 검사 + 실패 시 원복 + `--undo` 를 갖춘 스크립트로 만들어 사용자가 실행한다.
