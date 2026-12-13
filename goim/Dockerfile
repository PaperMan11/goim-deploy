# syntax=docker/dockerfile:1
# goim 12 个进程共用一个镜像：构建阶段一次编译全部二进制，运行阶段由 GOIM_SERVICE 选择入口。
# 构建上下文是仓库根目录（goim-all/），因此 COPY 路径带 goim/ 前缀。

FROM golang:1.25-alpine AS build
WORKDIR /src
# 国内网络下直连 proxy.golang.org / sum.golang.org 会超时
ENV GOPROXY=https://goproxy.cn,direct
ENV GOSUMDB=off

COPY goim/go.mod goim/go.sum ./
RUN go mod download

COPY goim/ ./

RUN set -eux; \
    for app in im-api im-msggateway im-msgtransfer im-push im-cron; do \
      CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o "/out/${app}" "./${app}/cmd"; \
    done; \
    for svc in auth conversation group msg relation user third; do \
      CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o "/out/${svc}-rpc" "./im-rpc/${svc}"; \
    done

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata gettext \
    && adduser -D -u 10001 -h /app app
ENV TZ=Asia/Shanghai

WORKDIR /app
COPY --from=build /out/ /app/bin/
COPY goim-deploy/goim/docker-entrypoint.sh /app/docker-entrypoint.sh
COPY goim-deploy/goim/config/ /app/etc-template/

RUN chmod +x /app/docker-entrypoint.sh \
    && mkdir -p /app/etc \
    && chown -R app:app /app

USER app
ENTRYPOINT ["/app/docker-entrypoint.sh"]
