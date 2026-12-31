// Copyright (C) 2026 Toitware ApS.

import artemis.service.brokers.broker show BrokerService
import artemis.service.containers show ContainerManager
import artemis.service.device show Device
import artemis.service.network show NetworkManager default-network-service_
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import artemis.service.synchronize show SynchronizeJob
import artemis.shared.server-config show ServerConfigHttp
import encoding.json
import expect show *
import http
import log
import net
import system.api.ethernet show EthernetService
import system.api.network show NetworkService
import system.base.firmware show FirmwareServiceProviderBase FirmwareWriter
import system.base.network show ProxyingNetworkServiceProvider
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests when a new firmware is validated, and when it is rolled back.

A short outage of the network or the broker must not lead to a rollback, but a
  firmware that can't connect at all must be rolled back.
*/

main:
  firmware-provider := TestFirmwareProvider
  firmware-provider.install
  ethernet-provider := FlakyEthernetProvider
  ethernet-provider.install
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
      --firmware-state={
        "firmware": "test-firmware",
        "max-offline": 60 * 60,
        "connections": [{ "type": "ethernet" }],
      }
  manager := NetworkManager log.default device
  manager.install
  runner := Runner storage device manager dog

  test-network-outage runner firmware-provider ethernet-provider
  test-broker-outage runner firmware-provider ethernet-provider
  test-broken-firmware runner firmware-provider ethernet-provider
  test-validated-firmware runner firmware-provider ethernet-provider

  // The providers would keep the process running.
  exit 0

/** The network can't be opened at first. */
test-network-outage runner/Runner firmware/TestFirmwareProvider ethernet/FlakyEthernetProvider:
  firmware.reset --pending
  ethernet.reset --failures=2
  runner.run --with-broker
  expect-equals 3 ethernet.attempts
  expect-equals 0 firmware.rollbacks
  expect-not firmware.is-validation-pending

/** The network works, but the broker can't be reached at first. */
test-broker-outage runner/Runner firmware/TestFirmwareProvider ethernet/FlakyEthernetProvider:
  firmware.reset --pending
  ethernet.reset --failures=0
  runner.run --with-broker --broker-delay=(Duration --ms=1_500)
  expect ethernet.attempts > 1
  expect-equals 0 firmware.rollbacks
  expect-not firmware.is-validation-pending

/** The new firmware never manages to connect. */
test-broken-firmware runner/Runner firmware/TestFirmwareProvider ethernet/FlakyEthernetProvider:
  timeout := Duration --s=3
  // Without a network.
  firmware.reset --pending
  ethernet.reset --failures=1_000_000
  elapsed := Duration.of: runner.run --with-broker --validation-timeout=timeout
  expect ethernet.attempts > 1
  expect-equals 1 firmware.rollbacks
  expect elapsed < timeout * 2

  // Without a broker.
  firmware.reset --pending
  ethernet.reset --failures=0
  elapsed = Duration.of: runner.run --no-with-broker --validation-timeout=timeout
  expect ethernet.attempts > 1
  expect-equals 1 firmware.rollbacks
  expect elapsed < timeout * 2

/** A validated firmware doesn't need to insist. It tries again later. */
test-validated-firmware runner/Runner firmware/TestFirmwareProvider ethernet/FlakyEthernetProvider:
  firmware.reset --no-pending
  ethernet.reset --failures=1
  runner.run --with-broker
  expect-equals 1 ethernet.attempts
  expect-equals 0 firmware.rollbacks

class Runner:
  storage_/Storage
  device_/Device
  manager_/NetworkManager
  dog_/Watchdog
  // Keeps the watchdogs of the synchronizers alive. They are never stopped.
  synchronizers_ ::= []

  constructor .storage_ .device_ .manager_ .dog_:

  /** Runs the synchronization once, as if the device had just started. */
  run -> none
      --with-broker/bool
      --broker-delay/Duration=Duration.ZERO
      --validation-timeout/Duration=SynchronizeJob.TIMEOUT-FIRMWARE-VALIDATION:
    storage_.ram-store SynchronizeJob.RAM-FIRMWARE-IS-CLEAN-KEY null
    manager_.connections_.do --values: it.quarantined-until_ = null

    network := net.open --service=default-network-service_
    socket := network.tcp-listen 0
    port := socket.local-address.port
    socket.close
    server-task/Task? := null
    if with-broker:
      server-task = task --background::
        sleep broker-delay
        // Doesn't have a goal for the device.
        (http.Server --max-tasks=4).listen (network.tcp-listen port)::
          | request/http.RequestIncoming writer/http.ResponseWriter |
            request.drain
            writer.out.write (json.encode null)

    scheduler := Scheduler log.default device_ --watchdog=dog_
    synchronizer := SynchronizeJob
        log.default
        device_
        ContainerManager log.default scheduler NullPinTriggerManager
        BrokerService log.default
            ServerConfigHttp "test"
                --host="localhost"
                --port=port
                --path="/"
                --use-tls=false
                --root-certificate-ders=null
                --device-headers=null
                --admin-headers=null
        []
        null
        --storage=storage_
        --validation-timeout=validation-timeout
    synchronizers_.add synchronizer
    scheduler.add-job synchronizer
    try:
      with-timeout --ms=30_000: synchronizer.run
    finally:
      if server-task: server-task.cancel
      network.close

/** A network that can't be opened the first few times. */
class FlakyEthernetProvider extends ProxyingNetworkServiceProvider:
  attempts/int := 0
  failures_/int := 0

  constructor:
    super "test/ethernet" --major=0 --minor=1
    provides EthernetService.SELECTOR --handler=this

  reset --failures/int -> none:
    attempts = 0
    failures_ = failures

  proxy-mask -> int: return NetworkService.PROXY-NONE

  open-network -> net.Interface:
    if attempts++ < failures_: throw "NO_LINK"
    return net.open --service=default-network-service_

  close-network network/net.Interface -> none:
    network.close

/** Firmware that is only able to be validated and rolled back. */
class TestFirmwareProvider extends FirmwareServiceProviderBase:
  is-validation-pending/bool := false
  rollbacks/int := 0

  constructor:
    super "test/firmware" --major=0 --minor=1

  reset --pending/bool -> none:
    is-validation-pending = pending
    rollbacks = 0

  validate -> bool:
    result := is-validation-pending
    is-validation-pending = false
    return result

  is-rollback-possible -> bool: return true
  rollback -> none: rollbacks++
  upgrade -> none: unreachable
  config-ubjson -> ByteArray: return #[]
  config-entry key/string -> any: return null
  content -> ByteArray?: return null
  uri -> string?: return null
  firmware-writer-open client/int from/int to/int -> FirmwareWriter: unreachable
