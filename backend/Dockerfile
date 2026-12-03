# 백엔드 이미지. 빌드 컨텍스트는 backend/ 이다.
#   docker build -t stockgraph-backend backend
# 테스트는 CI 의 별도 단계에서 돌리므로 여기서는 생략한다(Testcontainers 는 빌드 안에서 못 돈다).

FROM eclipse-temurin:21-jdk-alpine AS build
WORKDIR /src
# 의존성 층을 소스와 분리해 캐시가 오래 살게 한다
COPY gradlew settings.gradle build.gradle ./
COPY gradle gradle
RUN ./gradlew --no-daemon -q dependencies > /dev/null
COPY src src
RUN ./gradlew --no-daemon -q bootJar -x test \
 && java -Djarmode=tools -jar build/libs/*-SNAPSHOT.jar extract --layers --launcher --destination /extracted

FROM eclipse-temurin:21-jre-alpine
RUN addgroup -S app && adduser -S app -G app
WORKDIR /app
# 자주 바뀌는 층(application)을 마지막에 둔다
COPY --from=build /extracted/dependencies/ ./
COPY --from=build /extracted/spring-boot-loader/ ./
COPY --from=build /extracted/snapshot-dependencies/ ./
COPY --from=build /extracted/application/ ./
USER app
EXPOSE 8080
# 힙은 컨테이너 메모리 제한(mem_limit)의 비율로 잡는다
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=70 -XX:+ExitOnOutOfMemoryError -Duser.timezone=UTC"
HEALTHCHECK --interval=15s --timeout=3s --start-period=60s --retries=4 \
  CMD wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q UP || exit 1
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
