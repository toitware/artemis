// Copyright (C) 2026 Toitware ApS.

import artemis.service.containers show ContainerJob ContainerManager
import artemis.service.device show Device
import artemis.service.jobs show Job
import artemis.service.pin-trigger show PinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import expect show *
import log
import system.containers
import watchdog show WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests that the pin-trigger manager is told about containers that are installed
  and uninstalled while the device is running.
*/

/** A pin-trigger manager that only remembers the jobs it was told about. */
class TestPinTriggerManager implements PinTriggerManager:
  is-started/bool := false
  jobs/Map := {:}

  start jobs/List --scheduler/Scheduler --logger/log.Logger -> none:
    is-started = true
    jobs.do: rearm-job it

  update-job job/ContainerJob -> none:
    expect is-started
    if job.has-pin-triggers: jobs[job.name] = job
    else: jobs.remove job.name

  remove-job job/ContainerJob -> none:
    expect is-started
    jobs.remove job.name

  rearm-job job/ContainerJob -> none:
    if job.has-pin-triggers: jobs[job.name] = job

  prepare-deep-sleep jobs/List -> none:

main:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"

  id := random-uuid
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --firmware-state={:}
      --storage=Storage
  scheduler := Scheduler log.default device --watchdog=dog
  pin-manager := TestPinTriggerManager
  manager := ContainerManager log.default scheduler pin-manager
  // The image of this test can't be uninstalled.
  manager.images-bundled_.add containers.current

  // The pod of the device doesn't have any containers.
  manager.load { "connections": [] } {:}
  expect pin-manager.is-started

  // A new container must react to its pin without a restart of the device.
  job1 := create-job manager --pin=18
  manager.install job1
  expect-identical job1 (pin-manager.jobs.get "test")

  // An update of the code uninstalls the old container and installs the new one.
  manager.uninstall job1
  expect pin-manager.jobs.is-empty
  job2 := create-job manager --pin=19
  manager.install job2
  expect-identical job2 (pin-manager.jobs.get "test")

  manager.uninstall job2
  expect pin-manager.jobs.is-empty

  // The watchdog provider would keep the process running.
  exit 0

create-job manager/ContainerManager --pin/int -> ContainerJob:
  return manager.create
      --name="test"
      --id=containers.current
      --state=null
      --description={
        "id": "$containers.current",
        "triggers": { "gpio-high:$pin": pin },
      }
