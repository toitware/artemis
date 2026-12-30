// Copyright (C) 2024 Toitware ApS. All rights reserved.

import log
import system.storage

class Storage:
  /** UUID used to ensure that the flash's data is actually from us. */
  static FLASH-ENTRY-UUID_ ::= "ccf4efed-6825-44e6-b71d-1aa118d43824"

  static flash_/storage.Bucket ::= storage.Bucket.open --flash "toit.io/artemis"
  static ram_/storage.Bucket ::= storage.Bucket.open --ram "toit.io/artemis"

  /**
  The values that didn't fit into the RTC memory.

  Artemis shares the RTC memory with all containers. It must also work if a
    container has filled it up. The values are lost in the next deep sleep.
  */
  static unsaved_/Map ::= {:}

  flash-load key/string -> any:
    entry := flash_.get key
    if entry is not Map: return null
    if (entry.get "uuid") != FLASH-ENTRY-UUID_: return null
    return entry["data"]

  /**
  Stores the $value in the flash.

  Containers can store values in the same partition. If there isn't enough space
    left, then the $key has no value anymore. Artemis must be able to deal with
    that, because it couldn't update the device otherwise.
  */
  flash-store key/string value/any -> none:
    if value == null:
      flash_.remove key
      return
    entry := { "uuid": FLASH-ENTRY-UUID_, "data": value }
    exception := catch: flash_[key] = entry
    if not exception: return
    // The old value is outdated. The new one might fit into the space of the old one.
    flash_.remove key
    exception = catch: flash_[key] = entry
    if not exception: return
    log.error "not enough space in flash" --tags={"key": key, "error": exception}

  ram-load key/string -> any:
    return unsaved_.get key --if-absent=: ram_.get key

  ram-store key/string value/any -> none:
    unsaved_.remove key
    if value == null:
      ram_.remove key
      return
    exception := catch: ram_[key] = value
    if not exception: return
    log.warn "not enough RTC memory" --tags={"key": key, "error": exception}
    unsaved_[key] = value
    // Don't return to the old value after a deep sleep.
    ram_.remove key
