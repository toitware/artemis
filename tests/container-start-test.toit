// Copyright (C) 2026 Toitware ApS.

import artemis.service.containers show ContainerJob ContainerManager
import artemis.service.device show Device
import artemis.service.jobs show Job JobTime TaskJob
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import expect show *
import log
import monitor
import system.containers
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests that Artemis survives containers that can't be started, and
  containers that are installed and uninstalled while others are started.
*/

main arguments:
  // The containers of the test run the image of this test. They get a map
  // as arguments.
  if arguments is Map:
    if arguments.contains "forever": while true: sleep --ms=100
    return

  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=10

  test-failing-start dog
  test-concurrent-changes dog
  test-canceled-changes dog

  exit 0

/** A job that keeps the scheduler running until the $latch is set. */
class KeepRunningJob extends TaskJob:
  latch/monitor.Latch

  constructor .latch:
    super "keep-running" null

  schedule now/JobTime last/JobTime? -> JobTime?:
    return last ? null : now

  run -> none:
    latch.get

with-manager dog/Watchdog [block]:
  id := random-uuid
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --firmware-state={:}
      --storage=Storage
  scheduler := Scheduler log.default device --watchdog=dog
  manager := ContainerManager log.default scheduler NullPinTriggerManager
  // The image of this test can't be uninstalled.
  manager.images-bundled_.add containers.current
  scheduler.transition --runlevel=Job.RUNLEVEL-NORMAL

  done := monitor.Latch
  scheduler.add-job (KeepRunningJob done)
  scheduler-done := monitor.Latch
  task::
    error := catch --trace: scheduler.run
    scheduler-done.set error
  try:
    with-timeout --ms=60_000: block.call manager
  finally:
    done.set null
    scheduler.transition --runlevel=Job.RUNLEVEL-STOP
    expect-null scheduler-done.get

test-failing-start dog/Watchdog:
  with-manager dog: | manager/ContainerManager |
    // An image that Artemis knows, but the system doesn't.
    missing := random-uuid
    manager.images_.add missing
    apps := {
      "bad": {
        "id": "$missing",
        "triggers": { "boot": 1 },
      },
      "good": {
        "id": "$containers.current",
        "arguments": { "forever": true },
        "triggers": { "boot": 1 },
      },
    }
    manager.load { "connections": [], "apps": apps } {:}
    bad := manager.get --name="bad"
    good := manager.get --name="good"
    while not good.is-running: sleep --ms=10
    expect-not bad.is-running
    // The container is started again later.
    expect-not-null bad.scheduler-delayed-until_
    expect bad.scheduler-delayed-until_ > JobTime.now

test-concurrent-changes dog/Watchdog:
  with-manager dog: | manager/ContainerManager |
    // Uninstall the containers at different moments, so that some of them are just
    // being started.
    40.repeat: | yields/int |
      jobs := List 4: | index/int |
        job := manager.create
            --name="app-$index"
            --id=containers.current
            --state=null
            --description={
              "id": "$containers.current",
              "arguments": { "forever": true },
              "triggers": { "install": 1 },
            }
        manager.install job
        job
      yields.repeat: yield
      jobs.do: manager.uninstall it
      sleep --ms=20
      // None of the containers must have been started after it was uninstalled.
      jobs.do: | job/ContainerJob | expect-not job.is-running
    expect-equals 1 manager.scheduler_.jobs_.size

test-canceled-changes dog/Watchdog:
  with-manager dog: | manager/ContainerManager |
    description := {
      "id": "$containers.current",
      "arguments": { "forever": true },
      "triggers": { "install": 1 },
    }
    job := manager.create
        --name="app"
        --id=containers.current
        --state=null
        --description=description
    manager.install job
    // A container can request to go offline at any time. That cancels the
    // synchronization, which might just be updating a container.
    20.repeat: | yields/int |
      while not job.is-running: sleep --ms=5
      done := monitor.Latch
      update-task := task::
        try:
          manager.update job description
        finally:
          critical-do: done.set null
      yields.repeat: yield
      update-task.cancel
      done.get
      // The container must still be known to the scheduler.
      expect (manager.scheduler_.has-job job)
      expect-equals 2 manager.scheduler_.jobs_.size

    // A container that is uninstalled must not keep running.
    running := null
    while not running:
      running = job.running_
      sleep --ms=5
    uninstall-done := monitor.Latch
    uninstall-task := task::
      try:
        manager.uninstall job
      finally:
        critical-do: uninstall-done.set null
    yield
    uninstall-task.cancel
    uninstall-done.get
    expect-not job.is-running
    expect-equals 1 manager.scheduler_.jobs_.size
