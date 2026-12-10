Name: im-msgtransfer
Mode: pro
Log:
  ServiceName: im-msgtransfer
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11040
  Path: /metrics

MsgTransferConsumer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-transfer-topic
  GroupID: msg-transfer-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1
  KeySharding: true

MsgPersistentTopic:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-persist-topic
  GroupID: msg-persist-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1

MsgPushProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: msgtransfer-cache
  Topic: msgtransfer-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false
