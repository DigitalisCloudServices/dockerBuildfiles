unixsocket ${REDIS_RUNTIME_DIR}/redis.sock
unixsocketperm 700

io-threads ${REDIS_IO_THREADS}

save ""
appendonly no

maxmemory ${REDIS_MAXMEMORY}
maxmemory-policy allkeys-lru

enable-protected-configs no
enable-debug-command no
enable-module-command no

user default ${REDIS_DEFAULT_USER_AUTH} ~* &* +@all -flushall -flushdb -debug -config -keys -shutdown -replicaof -slaveof -module -acl +acl|whoami

loglevel notice

protected-mode yes
tcp-keepalive 300
timeout ${REDIS_IDLE_TIMEOUT}

lazyfree-lazy-eviction yes
lazyfree-lazy-expire yes
lazyfree-lazy-server-del yes
lazyfree-lazy-user-del yes

crash-log-enabled no

notify-keyspace-events ""

slowlog-log-slower-than 10000
slowlog-max-len 128

latency-tracking yes
latency-tracking-info-percentiles "50 99 99.9"
