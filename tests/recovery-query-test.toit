// Copyright (C) 2026 Toitware ApS.

import artemis.service.brokers.broker show BrokerService
import artemis.service.containers show ContainerManager
import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import artemis.service.synchronize show SynchronizeJob
import artemis.shared.server-config show ServerConfig ServerConfigHttp
import encoding.json
import expect show *
import http
import log
import net
import net.tcp
import watchdog show WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests that the device doesn't wait forever for a recovery server.
*/

main:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"

  id := random-uuid
  storage := Storage
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --storage=storage
      --firmware-state={:}
  scheduler := Scheduler log.default device --watchdog=dog
  server-config := ServerConfigHttp "test"
      --host="localhost"
      --port=1234
      --path="/"
      --root-certificate-ders=null
      --device-headers=null
      --admin-headers=null
  synchronizer := SynchronizeJob
      log.default
      device
      ContainerManager log.default scheduler NullPinTriggerManager
      BrokerService log.default server-config
      []
      null
      --storage=storage

  network := net.open
  test-answer synchronizer network server-config
  test-no-answer synchronizer network
  network.close

  // The watchdog provider would keep the process running.
  exit 0

test-answer synchronizer/SynchronizeJob network/net.Client server-config/ServerConfig:
  socket := network.tcp-listen 0
  server-task := task --background::
    (http.Server).listen socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      writer.out.write
          json.encode (server-config.to-service-json --der-serializer=: unreachable)
  broker := synchronizer.query-recovery-url
      --network=network
      --url="http://localhost:$socket.local-address.port/recover.json"
  expect-not-null broker
  server-task.cancel

test-no-answer synchronizer/SynchronizeJob network/net.Client:
  socket := network.tcp-listen 0
  accepted/tcp.Socket? := null
  server-task := task --background:: accepted = socket.accept
  with-timeout --ms=10_000:
    broker := synchronizer.query-recovery-url
        --network=network
        --url="http://localhost:$socket.local-address.port/recover.json"
        --timeout=(Duration --ms=500)
    expect-null broker
  expect-not-null accepted
