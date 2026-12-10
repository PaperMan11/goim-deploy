Name: im-cron
Mode: pro
Log:
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11020
  Path: /metrics

CronTask:
  MsgRetentionDays: 7
  ConvRetentionDays: 7
  DestructMsgIntervalSeconds: 300
  OnlineReconcileIntervalSeconds: 300
  StaleStatusSweepIntervalSeconds: 60

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false
