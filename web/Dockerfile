# syntax=docker/dockerfile:1
# goim-web-chat：构建 SDK wasm -> 构建 Vue 前端 -> Nginx 托管静态文件。
# Nginx 的反代配置不在这里，而是由 compose 挂载 nginx/templates 生成。
# 构建上下文是仓库根目录（goim-all/）。

# 1) 编译 goim-sdk-core 为 wasm（wasm 产物不入库，必须每次从源码构建）
FROM golang:1.26-alpine AS wasm
WORKDIR /src/goim-sdk-core
# 国内网络下直连 proxy.golang.org / sum.golang.org 会超时
ENV GOPROXY=https://goproxy.cn,direct
ENV GOSUMDB=off
COPY goim-sdk-core/go.mod goim-sdk-core/go.sum ./
RUN go mod download
COPY goim-sdk-core/ ./
RUN set -eux; \
    CGO_ENABLED=0 GOOS=js GOARCH=wasm go build -trimpath -ldflags "-s -w" -o /out/goim.wasm ./cmd/wasm; \
    cp "$(go env GOROOT)/lib/wasm/wasm_exec.js" /out/wasm_exec.js; \
    cp ./cmd/wasm/idb_wrapper.js /out/idb_wrapper.js

# 2) 构建前端（vite.config.ts 通过 ../goim-sdk-js 引用 SDK，必须保持同级目录结构）
FROM node:22-alpine AS build
WORKDIR /src
COPY goim-web-chat/package.json goim-web-chat/package-lock.json /src/goim-web-chat/
WORKDIR /src/goim-web-chat
RUN npm config set registry https://registry.npmmirror.com \
    && npm ci --no-audit --no-fund
WORKDIR /src
COPY goim-sdk-js/ /src/goim-sdk-js/
COPY goim-web-chat/ /src/goim-web-chat/
COPY --from=wasm /out/ /src/goim-web-chat/public/wasm/
WORKDIR /src/goim-web-chat
RUN npx vite build

# 3) 运行镜像：只放静态文件，反代与 TLS 由挂载的配置提供
FROM nginx:1.27-alpine
RUN rm -f /etc/nginx/conf.d/default.conf
COPY --from=build /src/goim-web-chat/dist/ /usr/share/nginx/html/
