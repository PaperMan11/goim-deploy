# syntax=docker/dockerfile:1
# goim-business：api / cron / migrate 三个二进制共用一个镜像。
# 与上游 goim-business/Dockerfile 的构建方式一致，运行阶段改用 alpine 以便提供健康检查所需的 wget。
# 构建上下文是仓库根目录（goim-all/）。

FROM golang:1.24-alpine AS build
WORKDIR /src/goim-business
# 国内网络下直连 proxy.golang.org / sum.golang.org 会超时
ENV GOPROXY=https://goproxy.cn,direct
ENV GOSUMDB=off

COPY goim-business/go.mod goim-business/go.sum ./
RUN go mod download

COPY goim-business/ ./
ARG VERSION=dev
RUN set -eux; \
    CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/api ./cmd/api; \
    CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o /out/migrate ./cmd/migrate; \
    CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/cron ./cmd/cron

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata \
    && adduser -D -u 10001 -h /app app
ENV TZ=Asia/Shanghai

WORKDIR /app
COPY --from=build /out/ /app/
# base.yaml 作为基线，prod.yaml 只声明 env 与安全默认值，密钥全部由 GOIM_BIZ_* 环境变量注入
COPY --from=build /src/goim-business/etc /app/etc

RUN chown -R app:app /app
USER app

EXPOSE 18180 18181 19191
# 不设 ENTRYPOINT，由 compose 的 command 选择 /app/api、/app/cron 或 /app/migrate
CMD ["/app/api", "-c", "/app/etc/prod.yaml"]
