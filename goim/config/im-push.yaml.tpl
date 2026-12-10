Name: im-push
Mode: pro
Log:
  ServiceName: im-push
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11050
  Path: /metrics

OfflinePushTopic:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-offline-push-topic
  GroupID: msg-offline-push-group
  Offset: last
  MinBytes: 1024
  MaxBytes: 1048576
  Processors: 4
  Consumers: 2

PushConsumer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1
  KeySharding: true

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: push-cache
  Topic: push-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

GatewayRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msggateway.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false
