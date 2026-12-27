#!/usr/bin/env bash

set -e
shopt -s extglob
. scripts/test_common.sh

emu_args_base="-no-window -no-audio -no-boot-anim -gpu swiftshader_indirect -read-only -no-snapshot -cores $core_count"
log_args="-show-kernel -logcat '' -logcat-output logcat.log"
emu_args=
emu_pid=

atd_min_api=30
atd_max_api=36
huge_ram_min_api=26

case $(uname -m) in
  'arm64'|'aarch64')
    if [ -n "$FORCE_32_BIT" ]; then
      echo "! ARM32 is not supported"
      exit 1
    fi
    arch=arm64-v8a
    ;;
  *)
    if [ -n "$FORCE_32_BIT" ]; then
      arch=x86
    else
      arch=x86_64
    fi

    ;;
esac

cleanup() {
  pkill -INT -P $$
  wait
  trap - EXIT
  rm -f magisk_*.img
  "$avd" delete avd -n test
  exit 1
}

test_error() {
  print_error "! An error occurred"
  cleanup
}

wait_for_boot() {
  set -e
  local state result
  while true; do
    # A stale/offline transport must not consume the entire boot deadline.
    if state="$(timeout 5 adb get-state 2>/dev/null)" && [ "$state" = "device" ]; then
      if result="$(timeout 5 adb exec-out getprop sys.boot_completed 2>/dev/null)"; then
        result=${result//$'\r'/}
        if [ "$result" = "1" ]; then
          return 0
        fi
      fi
    fi
    sleep 2
  done
}

wait_emu() {
  local which_pid status=0

  timeout "$boot_timeout" bash -c wait_for_boot &
  local wait_pid=$!

  # Preserve the original deadline and fail if the emulator exits early.
  wait -p which_pid -n "$emu_pid" "$wait_pid" || status=$?
  if [ "${which_pid:-}" != "$wait_pid" ]; then
    kill "$wait_pid" 2>/dev/null || true
    wait "$wait_pid" 2>/dev/null || true
    echo "! Emulator exited before ADB reported boot completed" >&2
    return 1
  fi
  if [ "$status" -ne 0 ]; then
    echo "! ADB did not report boot completed within the deadline (status $status)" >&2
    return "$status"
  fi
  return 0
}

dump_vars() {
  local val
  for name in $@; do
    eval val=\$$name
    echo $name=\"$val\"\;
  done
}

resolve_vars() {
  local arg_list="$1"
  local ver=$2
  local type=$3

  # Determine API level
  local api
  case $ver in
    +([0-9])) api=$ver ;;
    TiramisuPrivacySandbox) api=33 ;;
    UpsideDownCakePrivacySandbox) api=34 ;;
    VanillaIceCream) api=35 ;;
    Baklava) api=36 ;;
    37.2) api=37 ;;
    36*CANARY|canary-+([0-9])) api=10000 ;;
    *)
      print_error "! Unknown system image version '$ver'"
      exit 1
      ;;
  esac

  # Determine default image type
  if [ -z $type ]; then
    if [ $api -ge $atd_min_api -a $api -le $atd_max_api ]; then
      # Use the lightweight ATD images if possible
      type='aosp_atd'
    elif [ $api -gt $atd_max_api ]; then
      # Preview/beta release, no AOSP version available
      type='google_apis'
    else
      type='default'
    fi
  fi

  # Old Linux kernels will not boot with memory larger than 3GB
  local memory
  if [ $api -lt $huge_ram_min_api ]; then
    memory=3072
  else
    memory=8192
  fi

  emu_args="$emu_args_base -memory $memory"

  # System image variable and paths
  local avd_pkg="system-images;android-$ver;$type;$arch"
  local sys_img_dir="$ANDROID_HOME/system-images/android-$ver/$type/$arch"
  local ramdisk="$sys_img_dir/ramdisk.img"

  # Dump variables to output
  dump_vars $arg_list
}

dl_emu() {
  local avd_pkg=$1
  yes | "$sdk" --licenses > /dev/null 2>&1
  "$sdk" --channel=3 platform-tools emulator $avd_pkg
}

setup_emu() {
  local avd_pkg=$1
  dl_emu $avd_pkg
  echo no | "$avd" create avd -f -n test -k $avd_pkg
}

verify_page_size() {
  if [ -z "${expected_page_size:-}" ]; then
    return 0
  fi
  local page_size
  page_size="$(timeout 5 adb exec-out getconf PAGE_SIZE)" || return 1
  page_size=${page_size//$'\r'/}
  case "$page_size" in
    4096|16384) ;;
    *)
      echo "! Unsupported page size '$page_size'" >&2
      return 1
      ;;
  esac
  if [ "$expected_page_size" = "16384" ] && [ "$page_size" != "16384" ]; then
    echo "! Expected 16 KiB page size, got '$page_size'" >&2
    return 1
  fi
  echo "* Verified page size: $page_size bytes"
}

verify_data_space() {
  local data_df available
  if ! data_df="$(timeout 5 adb exec-out df -k /data/local/tmp)"; then
    echo "! Unable to measure guest data partition capacity" >&2
    return 1
  fi
  printf '%s\n' "$data_df"
  available="$(printf '%s\n' "$data_df" | tr -d '\r' | awk 'NR == 2 {print $4}')"
  if ! [[ "$available" =~ ^[0-9]+$ ]] || [ "$available" -lt 524288 ]; then
    echo "! API 37.2 guest has less than 512 MiB free (or unknown capacity)" >&2
    return 1
  fi
}

test_emu() {
  local variant=$1

  local magisk_args="-ramdisk magisk_${variant}.img -feature -SystemAsRoot"

  if [ -n "$AVD_TEST_LOG" ]; then
    rm -f logcat.log
    "$emu" @test $emu_args $log_args $magisk_args > kernel.log 2>&1 &
  else
    "$emu" @test $emu_args $magisk_args > /dev/null 2>&1 &
  fi

  emu_pid=$!
  wait_emu
  verify_page_size

  run_setup $variant

  adb reboot
  wait_emu
  verify_page_size

  run_tests

  kill -INT $emu_pid
  wait $emu_pid
}

test_main() {
  local avd_pkg ramdisk expected_page_size
  if [ "${2:-}" = "google_apis_ps16k" ]; then
    expected_page_size=16384
  elif [ "$1" = "37.2" ]; then
    # Verify and report the actual supported page size of the current ordinary image.
    expected_page_size=supported
  fi
  eval $(resolve_vars "emu_args avd_pkg ramdisk" $1 $2)
  if [ "$1" = "37.2" ]; then
    # The stock API 37.2 image exhausted /data during the APK push in CI.
    emu_args="$emu_args -partition-size 8192"
  fi

  # Specify an explicit port so that tests can run with other emulators running at the same time
  local emu_port=5682
  emu_args="$emu_args -port $emu_port"
  export ANDROID_SERIAL="emulator-$emu_port"

  setup_emu "$avd_pkg"

  # Restart ADB daemon just in case
  adb kill-server
  adb start-server

  # Launch stock emulator
  print_title "* Launching $avd_pkg"
  if [ "$1" = "37.2" ] && [ -n "$AVD_TEST_LOG" ]; then
    rm -f logcat.log
    "$emu" @test $emu_args $log_args > kernel.log 2>&1 &
  else
    "$emu" @test $emu_args >/dev/null 2>&1 &
  fi
  emu_pid=$!
  wait_emu
  verify_page_size
  if [ "$1" = "37.2" ]; then
    verify_data_space
  fi

  # Patch images
  if [ -z "$AVD_TEST_SKIP_DEBUG" ]; then
    ./build.py -v avd_patch "$ramdisk" magisk_debug.img
  fi
  if [ -z "$AVD_TEST_SKIP_RELEASE" ]; then
    ./build.py -vr avd_patch "$ramdisk" magisk_release.img
  fi

  kill -INT $emu_pid
  wait $emu_pid

  if [ -z "$AVD_TEST_SKIP_DEBUG" ]; then
    print_title "* Testing $avd_pkg (debug)"
    test_emu debug
  fi

  if [ -z "$AVD_TEST_SKIP_RELEASE" ]; then
    print_title "* Testing $avd_pkg (release)"
    test_emu release
  fi

  # Cleanup
  rm -f magisk_*.img
  "$avd" delete avd -n test
}

run_main() {
  local avd_pkg
  eval $(resolve_vars "emu_args avd_pkg" $1 $2)
  setup_emu "$avd_pkg"
  print_title "* Launching $avd_pkg"
  "$emu" @test $emu_args 2>/dev/null
}

dl_main() {
  local avd_pkg
  eval $(resolve_vars "avd_pkg" $1 $2)
  print_title "* Downloading $avd_pkg"
  dl_emu "$avd_pkg"
}

case "$1" in
  test )
    shift
    trap test_error EXIT
    export -f wait_for_boot
    set -x
    test_main "$@"
    ;;
  run )
    shift
    trap cleanup EXIT
    run_main "$@"
    ;;
  dl )
    shift
    dl_main "$@"
    ;;
  * )
    print_error "Unknown argument '$1'"
    exit 1
    ;;
esac

# Exit normally, don't run through cleanup again
trap - EXIT
