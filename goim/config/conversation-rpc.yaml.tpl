Name: conversation.rpc
ListenOn: 0.0.0.0:18020
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: conversation.rpc

Log:
  ServiceName: conversation.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28020
  Path: /metrics

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: conversation.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: conversation-cache
  Topic: conversation-cache-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
  EnableCache: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false
