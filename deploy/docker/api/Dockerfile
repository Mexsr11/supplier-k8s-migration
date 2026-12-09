FROM maven:3.9.9-eclipse-temurin-17 AS build
WORKDIR /workspace
COPY settings-docker.xml /root/.m2/settings.xml
COPY pom.xml .
RUN mvn -B -ntp dependency:go-offline
COPY src ./src
RUN mvn -B -ntp clean package

FROM eclipse-temurin:17-jre-jammy
RUN groupadd --gid 10001 app \
    && useradd --uid 10001 --gid app --no-create-home \
       --shell /usr/sbin/nologin app
WORKDIR /app
COPY --from=build --chown=10001:10001 \
  /workspace/target/*.jar /app/application.jar

ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75.0 -Duser.timezone=Asia/Shanghai"
USER 10001:10001
EXPOSE 8081
ENTRYPOINT ["java", "-jar", "/app/application.jar"]
