#!/bin/sh
# goim 统一入口：按 GOIM_SERVICE 渲染该服务的配置模板，再启动对应二进制。
# go-zero 的 conf.MustLoad 不会展开环境变量，所以密码/地址在这里用 envsubst 注入。
set -eu

: "${GOIM_SERVICE:?GOIM_SERVICE 未设置（例如 im-api / auth-rpc）}"

template="/app/etc-template/${GOIM_SERVICE}.yaml.tpl"
output="/app/etc/${GOIM_SERVICE}.yaml"

if [ ! -f "$template" ]; then
  echo "配置模板不存在: $template" >&2
  exit 1
fi

# 只替换白名单变量，避免误伤 YAML 中的其他 $ 字符
# OTEL_* 必须在这里登记：模板里写的是 ${OTEL_ENDPOINT} / ${OTEL_SAMPLER_*}，
# 不在白名单会被替换成空串，导致 Telemetry.Endpoint 为空（exporter 静默不启用）
envsubst '$REDIS_ADDR $REDIS_PASSWORD $MONGO_URI $ETCD_ADDR $KAFKA_BROKERS $KAFKA_PRODUCER_BATCH_SIZE $KAFKA_PRODUCER_BATCH_TIMEOUT $KAFKA_PRODUCER_BATCH_BYTES $S3_ENDPOINT $S3_PUBLIC_ENDPOINT $S3_ACCESS_KEY $S3_SECRET_KEY $S3_BUCKET $ADMIN_SECRET $JWT_ACCESS_SECRET $OTEL_ENDPOINT $OTEL_SAMPLER_ENTRY $OTEL_SAMPLER_GATEWAY $OTEL_SAMPLER_RPC $WS_MSG_TRACE_SAMPLE' \
  < "$template" > "$output"

exec "/app/bin/${GOIM_SERVICE}" -f "$output"
