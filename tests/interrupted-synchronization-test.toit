// Copyright (C) 2026 Toitware ApS.

import artemis-pkg.artemis
import artemis.service.brokers.broker show BrokerService
import artemis.service.containers show ContainerManager
import artemis.service.device show Device
import artemis.service.jobs show Job JobTime
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.service show run-artemis
import artemis.service.storage show Storage
import artemis.service.synchronize show SynchronizeJob
import expect show *
import log
import system.base.firmware show FirmwareServiceProviderBase FirmwareWriter
import system.containers
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .broker
import .utils

/**
Tests that nothing is lost if containers request to be offline at an unfortunate
  moment. That cancels the synchronization.
*/

main arguments:
  // The container of the device runs the image of this test. It gets a
  // map as arguments.
  if arguments is Map:
    if arguments.contains "forever": while true: sleep --ms=100
    artemis.reboot
    return

  firmware-provider := TestFirmwareProvider
  firmware-provider.install
  watchdog-provider := watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog
  watchdog-provider.install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=60

  with-broker --args=arguments --type="http": | broker/TestBroker |
    test-install broker dog
    test-retry broker dog
    test-firmware-upgrade broker dog firmware-provider
    test-offline-requests broker dog watchdog-provider

  // The providers and the backdoor would keep the process running.
  exit 0

/** Firmware that is only able to restart the device. */
class TestFirmwareProvider extends FirmwareServiceProviderBase:
  upgrades/int := 0

  constructor:
    super "test/firmware" --major=0 --minor=1

  is-validation-pending -> bool: return false
  is-rollback-possible -> bool: return false
  validate -> bool: return false
  upgrade -> none: upgrades++
  rollback -> none: unreachable
  config-ubjson -> ByteArray: return #[]
  config-entry key/string -> any: return null
  content -> ByteArray?: return null
  uri -> string?: return null
  firmware-writer-open client/int from/int to/int -> FirmwareWriter: unreachable

/** A storage that requests to be offline while it stores a new current state. */
class InterruptingStorage extends Storage:
  interrupted/bool := false

  flash-store key/string value/any -> none:
    if key == "current-state" and value and not interrupted:
      interrupted = true
      task:: artemis.run --offline: sleep --ms=100
      sleep --ms=20
    super key value

test-install broker/TestBroker dog/Watchdog:
  storage := InterruptingStorage
  // The device doesn't go to deep sleep, as another container is always running.
  worker := {
    "id": "$containers.current",
    "arguments": { "forever": true },
    "triggers": { "boot": 1 },
  }
  device := create-device broker storage --apps={ "worker": worker }
  (broker.backdoor as ToitHttpBackdoor).server.update-goal {
    "_device_id": "$device.id",
    "_goal": {
      "firmware": "test-firmware",
      "max-offline": 60 * 60,
      "connections": [],
      "apps": {
        "worker": worker,
        "rebooter": {
          "id": "$containers.current",
          "arguments": {:},
          "triggers": { "install": 1 },
        },
      },
    },
  }

  // The other container is always running. So this only returns after the new container
  // was installed and has rebooted the device.
  with-timeout --ms=20_000:
    run-artemis device broker.server-config
        --recovery-urls=null
        --no-start-ntp
        --watchdog=dog
        --storage=storage
        --pin-trigger-manager=NullPinTriggerManager
  expect storage.interrupted

create-device broker/TestBroker storage/Storage --apps/Map={:} -> Device:
  id := random-uuid
  broker.backdoor.create-device --device-id=id --state={ "identity": {:} }
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=TEST-ORGANIZATION-UUID
      --storage=storage
      --firmware-state={
        "firmware": "test-firmware",
        "max-offline": 60 * 60,
        "connections": [],
        "apps": apps,
      }
  // Forget the last test.
  device.scheduler-job-states-update null
  return device

create-synchronizer broker/TestBroker dog/Watchdog -> SynchronizeJob:
  storage := Storage
  device := create-device broker storage
  scheduler := Scheduler log.default device --watchdog=dog
  scheduler.transition --runlevel=Job.RUNLEVEL-NORMAL
  synchronizer := SynchronizeJob
      log.default
      device
      ContainerManager log.default scheduler NullPinTriggerManager
      BrokerService log.default broker.server-config
      []
      null
      --storage=storage
  synchronizer.scheduler_ = scheduler
  return synchronizer

test-retry broker/TestBroker dog/Watchdog:
  synchronizer := create-synchronizer broker dog
  previous := JobTime.now - (Duration --h=2)
  // The first run after a reset, and a later one.
  [null, previous].do: | last/JobTime? |
    synchronizer.scheduler-ran-last_ = last
    synchronizer.start
    yield
    expect synchronizer.is-running
    synchronizer.control --no-online
    expect-not synchronizer.is-running
    expect-null (synchronizer.schedule JobTime.now synchronizer.scheduler-ran-last_)
    synchronizer.control --no-online --close
    // The run was interrupted before it was synchronized. It must be repeated as soon as
    // possible, and not after 'max-offline'.
    now := JobTime.now
    expect (synchronizer.schedule now synchronizer.scheduler-ran-last_) <= now

  // A run that has synchronized doesn't need to be repeated.
  synchronizer.scheduler-ran-last_ = previous
  synchronizer.control --online
  device := synchronizer.device_
  synchronized-last := device.synchronized-last-us
  synchronizer.start
  while device.synchronized-last-us == synchronized-last: sleep --ms=10
  synchronizer.control --no-online
  synchronizer.control --no-online --close
  synchronizer.control --online --close
  now := JobTime.now
  expect (synchronizer.schedule now synchronizer.scheduler-ran-last_) > now + (Duration --m=50)

test-firmware-upgrade broker/TestBroker dog/Watchdog provider/TestFirmwareProvider:
  synchronizer := create-synchronizer broker dog
  synchronizer.control --online
  synchronizer.start
  while synchronizer.state_ != SynchronizeJob.STATE-CONNECTED-TO-BROKER: sleep --ms=10
  // As if a new firmware was just written.
  synchronizer.is-firmware-upgrade-pending_ = true
  synchronizer.control --no-online
  expect-not synchronizer.is-running
  expect-equals 1 provider.upgrades

test-offline-requests broker/TestBroker dog/Watchdog provider/watchdog.WatchdogServiceProvider:
  synchronizer := create-synchronizer broker dog
  is-watching := : not provider.dogs_["toit.io/artemis/synchronize"].is-stopped
  expect is-watching.call
  2.repeat: synchronizer.control --no-online
  expect-not is-watching.call
  synchronizer.control --no-online --close
  // The other request is still active. The device must not be restarted because it
  // doesn't synchronize.
  expect-not is-watching.call
  synchronizer.control --no-online --close
  expect is-watching.call
