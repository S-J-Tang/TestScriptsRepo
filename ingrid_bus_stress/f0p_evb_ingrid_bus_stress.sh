#!/bin/bash

# Script version, bump it on every release (see release note)
SCRIPT_VERSION="v01"

# Usage variable define and assign
bus_type=$1
total_loop_time=$2
slot=$3
eid=""
unit_test_time=10
current_time=$(date "+%Y.%m.%d-%H:%M:%S")
result_file="f0p_ingrid_${bus_type}_stress_log"_$current_time.txt
board_type=-1
vr_vendor_type=-1
vr_vendor_module=-1
tmp_type=-1
i2c_retry_time=3
stress_fail_flag=0
current_loop=0
sensor_polling_restored=0
sensor_polling_stopped=0
sensor_polling_restore_failed=0
clk_path_touched=0

# MMC GPIO numbers (sb-in plat_gpio.h, raw gpio_cfg number)
GPIO_MMC_U684_OE=0x15        # U618 312.5M CLK GEN and its EEPROM (bus 3)
GPIO_EN_MMC_CLKGEN_SW_R=0x75 # U86 EEPROM (bus 3) and U200045 EEPROM (bus 2, EVB only)

# print message color define
Info='\033[0;32m'
Error='\033[0;31m'
Warning='\033[1;33m'
NoColor='\033[0m'

# PLDM OEM 0x04 sensor polling: IANA(15 a0 00) + set_value (0: stop, 1: start)
# Response: Rx: 00 3f 04 <cc> 15 a0 00 <set_value>, awk $6 is the completion code
function set_sensor_polling()
{
  local value=$1
  local res=""
  local cc=""

  res=$(pldmtool raw -m $eid -d 0x80 0x3F 0x04 0x15 0xa0 0x00 $value 2>&1)
  cc=$(printf '%s\n' "$res" | grep 'Rx:' | awk '{print $6}')
  if [[ "$cc" != 00 ]]; then
    log_message "${Error}Set BIC sensor polling to ${value} failed, cc: '${cc}'${NoColor}"
    log_message "${Error}pldmtool output: ${res}${NoColor}"
    return 1
  fi
  return 0
}

restore_sensor_polling_once() {
  if [ "$sensor_polling_stopped" -eq 1 ] && [ "$sensor_polling_restored" -eq 0 ]; then
    sensor_polling_restored=1
    if set_sensor_polling 0x01; then
      log_message "Start BIC sensor polling...."
    else
      sensor_polling_restore_failed=1
      log_message "${Error}BIC sensor polling is still stopped, run 'set_sensor_polling all 1' on MMC console.${NoColor}"
    fi
  fi
}

cleanup() {
  restore_clk_path_once
  restore_sensor_polling_once
}
trap cleanup EXIT

function help()
{
  printf "${Info}F0P Ingrid bus stress ${SCRIPT_VERSION}${NoColor}\n"
  printf "${Info}Usage: $1 [i2c|i3c] [loop time] [slot_id]${NoColor}\n"
  printf "EX: $1 i2c 1 3\n"
  printf "    $1 i3c 1 3\n"
  exit 1
}

function resolve_i2c_eid()
{
  local neigh_output=""
  local target_dev=""
  local matched_eids=""
  local match_count=0

  target_dev="mctpi2c$((101 + slot))"
  neigh_output=$(mctp neigh 2>&1)
  if [ $? -ne 0 ]; then
    log_message "${Error}Failed to execute 'mctp neigh': ${neigh_output}${NoColor}"
    return 1
  fi

  matched_eids=$(printf '%s\n' "$neigh_output" | awk -v dev="$target_dev" '
    $1 == "eid" && $5 == "dev" && $6 == dev && $7 == "lladdr" { print $2 }
  ')
  match_count=$(printf '%s\n' "$matched_eids" | awk 'NF { count++ } END { print count+0 }')

  if [ "$match_count" -eq 0 ]; then
    log_message "${Error}Cannot find slot ${slot} in 'mctp neigh' (expected dev ${target_dev}).${NoColor}"
    return 1
  fi
  if [ "$match_count" -ne 1 ]; then
    log_message "${Error}Found multiple EIDs for ${target_dev}: $(printf '%s' "$matched_eids" | tr '\n' ' ').${NoColor}"
    return 1
  fi

  eid=$matched_eids
  if ! [[ "$eid" =~ ^[0-9]+$ ]]; then
    log_message "${Error}Invalid EID '${eid}' returned by 'mctp neigh'.${NoColor}"
    return 1
  fi

  log_message "Resolved slot ${slot} (${target_dev}) to EID ${eid}."
  return 0
}

function resolve_i3c_eid()
{
  local neigh_output=""
  local target_suffix=""
  local matched_eids=""
  local match_count=0

  target_suffix=$(printf '%02d' $((slot * 10)))
  neigh_output=$(mctp neigh 2>&1)
  if [ $? -ne 0 ]; then
    log_message "${Error}Failed to execute 'mctp neigh': ${neigh_output}${NoColor}"
    return 1
  fi

  matched_eids=$(printf '%s\n' "$neigh_output" | awk -v suffix="$target_suffix" '
    $1 == "eid" && $5 == "dev" && $6 == "mctpi3c0" &&
    $7 == "lladdr" && tolower($8) ~ (":" tolower(suffix) "$") { print $2 }
  ')
  match_count=$(printf '%s\n' "$matched_eids" | awk 'NF { count++ } END { print count+0 }')

  if [ "$match_count" -eq 0 ]; then
    log_message "${Error}Cannot find slot ${slot} in 'mctp neigh' (expected mctpi3c0 lladdr ending in :${target_suffix}).${NoColor}"
    return 1
  fi
  if [ "$match_count" -ne 1 ]; then
    log_message "${Error}Found multiple I3C EIDs for slot ${slot}: $(printf '%s' "$matched_eids" | tr '\n' ' ').${NoColor}"
    return 1
  fi

  eid=$matched_eids
  if ! [[ "$eid" =~ ^[0-9]+$ ]]; then
    log_message "${Error}Invalid EID '${eid}' returned by 'mctp neigh'.${NoColor}"
    return 1
  fi

  log_message "Resolved slot ${slot} (mctpi3c0 lladdr suffix :${target_suffix}) to EID ${eid}."
  return 0
}

function resolve_bus_eid()
{
  case "$bus_type" in
    i2c) resolve_i2c_eid ;;
    i3c) resolve_i3c_eid ;;
  esac
}

function log_message() {
  local message="$1"
  printf '%b\n' "${message}" | tee >(sed $'s/\033[[][^A-Za-z]*m//g' >> "$result_file")
}

# Format an 8-bit wire address for logging as "7-bit(8-bit)", e.g. 0x40 -> "0x20(0x40)"
function addr_fmt()
{
  printf '0x%02X(0x%02X)' $(( $1 >> 1 )) $(( $1 ))
}

function wrapper()
{
  loop_count=0
  ret=0

  while [[ $loop_count -lt $unit_test_time ]]; do
    # Call function and change i2c bus number to IPMI i2c maste W/R format (x*2+1)
    $1 $((($2 - 1 )* 2 + 1)) $3 $4 $5
    ret=$?
    if [[ $ret -ne 0 ]]; then
      break
    fi
    loop_count=$(($loop_count + 1))
  done
  if [[ $ret -eq 0 ]]; then
    log_message "Bus $2 $6 address $(addr_fmt $3) Success"
  else
    log_message "${Warning}Bus $2 $6 address $(addr_fmt $3) Failed at unit test loop $loop_count${NoColor}"
    stress_fail_flag=1
  fi
  return $ret

}

function i2c_master_read()
{
  bus=$1
  address=$2
  read_len=$3
  register=$4

  loop_cnt=0

  while [[ $loop_cnt -lt $i2c_retry_time ]]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x01 0x15 0xa0 0x00 0x18 0x52 $bus $address $read_len $register 2>/dev/null | grep 'Rx:')
    if [[ $? -eq 0 ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      if [[ $completion_code == 00 ]]; then
        # printf "Completion code 00, exiting loop.\n"
        return 0
      fi
    fi
    # printf "grep 'Rx:' failed, retrying... ($((loop_count1 + 1)))\n"
    loop_cnt=$(($loop_cnt + 1))
  done

  # printf "i2c_master_read retry reached max $i2c_retry_time times\n"
  return 1
}

# IPMI 0x52 uses a zero read length for a write-only transaction.
function i2c_mux_vr_read()
{
  local wire_bus=$1
  local vr_address=$2
  local channel=$3
  local register=$4

  if ! i2c_master_read "$wire_bus" 0xE6 0x00 "$channel"; then
    log_message "${Warning}U773 mux 0x73(0xE6) select failed, channel ${channel}.${NoColor}"
    return 1
  fi
  i2c_master_read "$wire_bus" "$vr_address" 0x01 "$register"
}

# OEM 1S GET_SET_GPIO (NetFn 0x38, Cmd 0x41) over the PLDM IPMI bridge.
# Data: IANA(3) + option(1: set output) + gpio number + value + 0xFF (use raw gpio number)
function set_mmc_gpio()
{
  local gpio_num=$1
  local value=$2
  local name=$3
  local retry=0
  local ret=""
  local completion_code=""
  local status=""

  while [ $retry -lt $i2c_retry_time ]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x01 0x15 0xa0 0x00 0xE0 0x41 0x15 0xa0 0x00 0x01 $gpio_num $value 0xFF 2>/dev/null | grep 'Rx:')
    if [[ $? -eq 0 && -n "$ret" ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      status=$(echo "$ret" | awk '{print $17}')
      if [[ $completion_code == 00 && $((16#$status)) -eq $value ]]; then
        return 0
      fi
    fi
    retry=$((retry + 1))
  done

  log_message "${Warning}Set MMC GPIO ${name}(${gpio_num}) to ${value} failed, cc: ${completion_code}, status: ${status}${NoColor}"
  return 1
}

# Same rule as sb-in clk_path_select(): U86 and U618 EEPROMs both answer 0x50 on bus 3,
# so close both paths first and never open the two together.
# $1: u618 | u86 | none
function clk_path_select()
{
  clk_path_touched=1
  set_mmc_gpio $GPIO_EN_MMC_CLKGEN_SW_R 0 "EN_MMC_CLKGEN_SW_R" || return 1
  set_mmc_gpio $GPIO_MMC_U684_OE 0 "MMC_U684_OE" || return 1

  case "$1" in
    u618) set_mmc_gpio $GPIO_MMC_U684_OE 1 "MMC_U684_OE" || return 1 ;;
    u86) set_mmc_gpio $GPIO_EN_MMC_CLKGEN_SW_R 1 "EN_MMC_CLKGEN_SW_R" || return 1 ;;
  esac
  return 0
}

# Close both clock paths after a group is done; a failed close fails the stress
function clk_path_close()
{
  if ! clk_path_select none; then
    log_message "${Warning}Close clock paths failed.${NoColor}"
    stress_fail_flag=1
    return 1
  fi
  return 0
}

restore_clk_path_once() {
  if [ "$clk_path_touched" -eq 1 ]; then
    clk_path_touched=0
    clk_path_select none
    clk_path_touched=0
  fi
}

function hex_to_binary()
{
    out=""
    for (( i=0; i<${#1}; i++ )); do
        dec=`printf "%d" 0x${1:$i:1}`
        [ $dec -ge 8 ] && dec=$(($dec-8)) && out="${out}1" || out="${out}0"
        [ $dec -ge 4 ] && dec=$(($dec-4)) && out="${out}1" || out="${out}0"
        [ $dec -ge 2 ] && dec=$(($dec-2)) && out="${out}1" || out="${out}0"
        [ $dec -ge 1 ] && dec=$(($dec-1)) && out="${out}1" || out="${out}0"
    done
    echo -n "$out"
}

function get_board_type()
{
  local retry=0
  local ret=""
  local completion_code=""
  local board_type_tmp=""

  while [ $retry -lt $i2c_retry_time ]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x1 0x15 0xa0 0x0 0x18 0x52 21 0x4C 0x01 0x37 2>/dev/null | grep 'Rx:')
    if [[ $? -eq 0 && -n "$ret" ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      board_type_tmp=$(echo "$ret" | awk '{print $13}')
      if [[ $completion_code == 00 ]]; then
        b=`hex_to_binary $board_type_tmp`
        board_type=${b:6:2}
        case $board_type in
          "00")
            log_message "The board type is INGRID_LPD, board_type: ${board_type}"
            return 0
            ;;
          "01")
            log_message "The board type is INGRID_PT, board_type: ${board_type}"
            return 0
            ;;
          "10")
            log_message "The board type is PTTV, board_type: ${board_type}"
            return 0
            ;;
          "11")
            log_message "The board type is EVB, board_type: ${board_type}"
            return 0
            ;;
          *)
            log_message "${Error}Unable to determine board type, received board_type: ${board_type}.${NoColor}"
            return 1
            ;;
        esac
      fi
    fi
    retry=$((retry+1))
    sleep 1
  done

  log_message "${Error}Failed to get board type after $i2c_retry_time attempts.${NoColor}"
  return 1
}

function get_board_rev_id()
{
  local retry=0
  local ret=""
  local completion_code=""
  local rev_id_tmp=""
  local rev_id=0
  # U753 PCA6416A Input Port 0 bit[6:4], same as sb-in board_rev_id_name[]
  local stage_name=(POC1 POC2 EVT1 EVT2 DVT PVT MP TBD)

  while [ $retry -lt $i2c_retry_time ]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x01 0x15 0xa0 0x00 0x18 0x52 1 0x42 0x01 0x00 2>/dev/null | grep 'Rx:')
    if [[ $? -eq 0 && -n "$ret" ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      rev_id_tmp=$(echo "$ret" | awk '{print $13}')
      if [[ $completion_code == 00 && -n "$rev_id_tmp" ]]; then
        # bit[6:4] is 3 bits, so rev_id is always 0~7
        rev_id=$(( (16#$rev_id_tmp >> 4) & 0x07 ))
        log_message "The board stage is ${stage_name[$rev_id]} (${rev_id})"
        return 0
      fi
    fi
    retry=$((retry+1))
    sleep 1
  done

  log_message "${Error}Failed to get board rev id after $i2c_retry_time attempts.${NoColor}"
  return 1
}

function get_vr_vendor_type()
{
  local retry=0
  local ret=""
  local completion_code=""
  local vr_vendor_type_tmp=""
  while [ $retry -lt $i2c_retry_time ]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x01 0x15 0xa0 0x00 0x18 0x52 1 0x42 0x01 0x00 2>/dev/null | grep 'Rx:')

    if [[ $? -eq 0 && -n "$ret" ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      vr_vendor_type_tmp=$(echo "$ret" | awk '{print $13}')

      if [[ $completion_code == 00 ]]; then
        # convert hex string to decimal, then keep lower 4 bits only
        vr_vendor_module=$((16#$vr_vendor_type_tmp))
        vr_vendor_module=$((vr_vendor_module & 0x0F))

        # Ingrid VR_VENDOR_TYPE mapping from sb-in init_plat_config:
        # 0/3: MPS, 1/4/6: SNI, 2/5: RNS.
        case $vr_vendor_module in
          0|3) vr_vendor_type=0 ;; # MPS
          1|4|6) vr_vendor_type=1 ;; # SNI
          2|5) vr_vendor_type=2 ;; # RNS
          *) vr_vendor_type=-1 ;;
        esac

        log_message "VR raw register value: 0x${vr_vendor_type_tmp}, masked value: 0x$(printf '%X' $vr_vendor_module)"

        case $vr_vendor_type in
          0)
            log_message "The VR type is MPS, vr_vendor_type: ${vr_vendor_type}"
            return 0
            ;;
          1)
            log_message "The VR type is SNI, vr_vendor_type: ${vr_vendor_type}"
            return 0
            ;;
          2)
            log_message "The VR type is RNS, vr_vendor_type: ${vr_vendor_type}"
            return 0
            ;;
          *)
            log_message "${Error}Unable to determine VR type, raw: 0x${vr_vendor_type_tmp}, masked: 0x$(printf '%X' $vr_vendor_module), vr_vendor_type: ${vr_vendor_type}.${NoColor}"
            return 1
            ;;
        esac
      else
        log_message "${Warning}Read VR vendor type failed, completion_code: ${completion_code}${NoColor}"
      fi
    fi

    retry=$((retry+1))
    sleep 1
  done

  log_message "${Error}Failed to get vr vendor type after $i2c_retry_time attempts.${NoColor}"
  return 1
}

function get_tmp_type()
{
  # sb-in init_tmp_vendor_type(): MPS uses TMP432; SNI/RNS use EMC1413.
  case "$vr_vendor_type" in
    0)
      tmp_type=1
      log_message "The TMP type is TMP432"
      ;;
    *)
      tmp_type=2
      log_message "The TMP type is EMC1413"
      ;;
  esac
  return 0
}

# CPLD 0x38 bit[7]: MMC_PWR_EN (1: power on), same register as sb-in CPLD_OFFSET_MMC_PWR_EN.
# Write 0x80 like sb-in astrid_power_set_and_check(1), then wait for the power sequence.
# MMC_PWR_EN has no effect while the CPLD is in 1-step mode.
function power_on()
{
  log_message "Power on the system (write CPLD 0x38 = 0x80)...."
  if ! i2c_master_read 21 0x4c 0x00 "0x38 0x80"; then
    log_message "${Error}Write CPLD 0x38 failed, completion code: ${completion_code}${NoColor}"
    return 1
  fi
  sleep 2
  return 0
}

# CPLD 0x00 bit[4]: FM_P3V3_CLK_EN, set once the power sequence has turned on the clock rail.
# A 0 may mean the sequence is still running, so keep polling before reporting power off.
function check_power_on()
{
  local retry=0
  local ret=""
  local completion_code=""
  local pwr_reg=""

  while [ $retry -lt $i2c_retry_time ]; do
    ret=$(pldmtool raw -m $eid -d 0x80 0x3f 0x01 0x15 0xa0 0x00 0x18 0x52 21 0x4c 0x01 0x00 2>/dev/null | grep 'Rx:')
    if [[ $? -eq 0 && -n "$ret" ]]; then
      completion_code=$(echo "$ret" | awk '{print $12}')
      pwr_reg=$(echo "$ret" | awk '{print $13}')
      if [[ $completion_code == 00 && -n "$pwr_reg" ]]; then
        if (( (16#$pwr_reg & 0x10) != 0 )); then
          log_message "The system is power on (CPLD 0x00: 0x${pwr_reg})"
          return 0
        fi
        log_message "${Warning}FM_P3V3_CLK_EN is not on yet (CPLD 0x00: 0x${pwr_reg})${NoColor}"
      else
        log_message "${Warning}Read power status failed, completion code: ${completion_code}${NoColor}"
      fi
    fi
    retry=$((retry + 1))
    sleep 1
  done

  log_message "${Error}The system is not power on (CPLD 0x00: 0x${pwr_reg}), power on failed (check CPLD 1-step mode).${NoColor}"
  return 1
}

main() {

  if [ $# -ne 3 ];then
  help $0
  fi

  log_message "${Info}F0P Ingrid bus stress script ${SCRIPT_VERSION}${NoColor}"

  if [[ "$bus_type" != "i2c" && "$bus_type" != "i3c" ]]; then
    log_message "${Error}Bus type must be 'i2c' or 'i3c'.${NoColor}"
    return 2
  fi
  if ! [[ "$total_loop_time" =~ ^[1-9][0-9]*$ ]]; then
    log_message "${Error}Loop time must be a positive integer.${NoColor}"
    return 2
  fi
  if ! [[ "$slot" =~ ^[1-4]$ ]]; then
    log_message "${Error}Slot ID must be 1, 2, 3, or 4.${NoColor}"
    return 2
  fi
  resolve_bus_eid || return 1

  # Script start

  log_message "${Info}=============== F0P INGRID ${bus_type} stress start ===============${NoColor}"
  if ! set_sensor_polling 0x00; then
    log_message "${Error}Failed to stop BIC sensor polling, check MMC FW supports PLDM OEM 0x04.${NoColor}"
    return 1
  fi
  sensor_polling_stopped=1
  sleep 2s
  log_message "Stop BIC sensor polling...."

  if ! power_on; then
    log_message "${Error}power_on failed.${NoColor}"
    return 1
  fi
  check_power_on
  if [ $? -ne 0 ]; then
    log_message "${Error}check_power_on failed.${NoColor}"
    return 1
  fi
  get_board_type
  if [ $? -ne 0 ]; then
    log_message "${Error}get_board_type failed.${NoColor}"
    return 1
  fi
  get_board_rev_id
  if [ $? -ne 0 ]; then
    log_message "${Error}get_board_rev_id failed.${NoColor}"
    return 1
  fi
  # todo
  # get_ubc_vendor_type
  # if [ $? -ne 0 ]; then
  #   log_message "${Error}get_board_rev_id failed.${NoColor}"
  #   return 1
  # fi
  get_vr_vendor_type
  if [ $? -ne 0 ]; then
    log_message "${Error}get_vr_vendor_type failed.${NoColor}"
    return 1
  fi
  # todo
  get_tmp_type
  if [ $? -ne 0 ]; then
   log_message "${Error}get_tmp_type failed.${NoColor}"
   return 1
  fi

  while [[ $current_loop -lt $total_loop_time ]];do
    log_message "${Info}=============== LOOP: $(($current_loop + 1)) ===============${NoColor}"
    current_loop=$((current_loop + 1))

    # Addresses passed to the PLDM I2C command are 8-bit wire addresses; the log prints 7-bit(8-bit).
    log_message "============= [Bus 1A] ==========="
    wrapper i2c_master_read 1 0x40 0x01 0x00 "U641_PCA6416"
    wrapper i2c_master_read 1 0x42 0x01 0x00 "U753_PCA6416"
    wrapper i2c_master_read 1 0x92 0x01 0x00 "TOP_INLET_TEMP"
    wrapper i2c_master_read 1 0x94 0x01 0x00 "BOT_INLET_TEMP"
    wrapper i2c_master_read 1 0x96 0x01 0x00 "BOT_OUTLET_TEMP"
    wrapper i2c_master_read 1 0xA0 0x04 "0x00 0x00" "BLACKBOX_EEPROM"
    wrapper i2c_master_read 1 0xCE 0x01 0x00 "U85_100M_CLK_BUFFER"
    wrapper i2c_master_read 1 0xD8 0x01 0x00 "U690_100M_CLK_BUFFER"

    log_message "============= [Bus 2A] ==========="
    case "$vr_vendor_type" in
      0)
        wrapper i2c_master_read 2 0x20 0x01 0x00 "PU1_VR"
        wrapper i2c_master_read 2 0x24 0x01 0x00 "PU2_VR"
        wrapper i2c_master_read 2 0x28 0x01 0x00 "PU3_VR"
        wrapper i2c_master_read 2 0x2C 0x01 0x00 "PU4_VR"
        wrapper i2c_master_read 2 0x30 0x01 0x00 "PU5_VR"
        wrapper i2c_master_read 2 0x34 0x01 0x00 "PU6_VR"
        ;;
      1)
        wrapper i2c_master_read 2 0x60 0x01 0x00 "PU1_VR"
        wrapper i2c_master_read 2 0x64 0x01 0x00 "PU2_VR"
        wrapper i2c_master_read 2 0x68 0x01 0x00 "PU3_VR"
        wrapper i2c_master_read 2 0x6C 0x01 0x00 "PU4_VR"
        wrapper i2c_master_read 2 0x70 0x01 0x00 "PU5_VR"
        wrapper i2c_master_read 2 0x74 0x01 0x00 "PU6_VR"
        ;;
      2)
        wrapper i2c_master_read 2 0xC0 0x01 0x00 "PU1_VR"
        wrapper i2c_master_read 2 0xC4 0x01 0x00 "PU2_VR"
        wrapper i2c_master_read 2 0xC8 0x01 0x00 "PU3_VR"
        wrapper i2c_master_read 2 0xCC 0x01 0x00 "PU4_VR"
        wrapper i2c_master_read 2 0xD0 0x01 0x00 "PU5_VR"
        wrapper i2c_master_read 2 0xD4 0x01 0x00 "PU6_VR"
        ;;
    esac
    case "$tmp_type" in
      1)
        wrapper i2c_master_read 2 0x9A 0x01 0x00 "U110_ZORA00_ZORA01_TEMP"
        wrapper i2c_master_read 2 0x98 0x01 0x00 "U622_HAMSA_TEMP"
        ;;
      2)
        wrapper i2c_master_read 2 0x38 0x01 0x00 "U110_ZORA00_ZORA01_TEMP"
        wrapper i2c_master_read 2 0xD8 0x01 0x00 "U622_HAMSA_TEMP"
        ;;
    esac

    log_message "============= [Bus 3A] ==========="
    # U86 and U618 EEPROMs both answer 0x50 on bus 3: open one path, test its
    # CLK GEN + EEPROM, close it, then open the next one.
    # U618 path: MMC_U684_OE high -> U618 CLK GEN and its EEPROM (M24256, 2-byte offset)
    if clk_path_select u618; then
      wrapper i2c_master_read 3 0x10 0x01 0x00 "U618_312_5M_CLK_GEN"
      wrapper i2c_master_read 3 0xA0 0x04 "0x00 0x00" "U618_CLK_FW_EEPROM"
    else
      log_message "${Warning}Open U618 clock path failed; skipping U618 and its EEPROM.${NoColor}"
      stress_fail_flag=1
    fi
    clk_path_close
    # U86 path: EN_MMC_CLKGEN_SW_R high -> U86 CLK GEN and its EEPROM (M24C16, 1-byte offset)
    if clk_path_select u86; then
      wrapper i2c_master_read 3 0x12 0x01 0x00 "U86_100M_CLK_GEN"
      wrapper i2c_master_read 3 0xA0 0x04 0x00 "U86_CLK_FW_EEPROM"
    else
      log_message "${Warning}Open U86 clock path failed; skipping U86 and its EEPROM.${NoColor}"
      stress_fail_flag=1
    fi
    clk_path_close
    wrapper i2c_master_read 3 0xCA 0x01 0x00 "U712_100M_CLK_BUFFER"
    wrapper i2c_master_read 3 0xDE 0x01 0x00 "U88_100M_CLK_BUFFER"
    case "$tmp_type" in
      1)
        wrapper i2c_master_read 3 0x98 0x01 0x00 "U109_ZORA10_ZORA11_TEMP"
        wrapper i2c_master_read 3 0x9A 0x01 0x00 "U623_OWL_TEMP"
        ;;
      2)
        wrapper i2c_master_read 3 0xD8 0x01 0x00 "U109_ZORA10_ZORA11_TEMP"
        wrapper i2c_master_read 3 0x38 0x01 0x00 "U623_OWL_TEMP"
        ;;
    esac
    case "$vr_vendor_type" in
      0)
        wrapper i2c_master_read 3 0xD8 0x01 0x00 "PU626_VR"
        wrapper i2c_master_read 3 0xDC 0x01 0x00 "PU11_VR"
        wrapper i2c_master_read 3 0xD4 0x01 0x00 "PU624_VR"
        wrapper i2c_master_read 3 0x9E 0x01 0x00 "U487_EUSB_REPEATER"
        ;;
      1)
        wrapper i2c_master_read 3 0x98 0x01 0x00 "PU626_VR"
        wrapper i2c_master_read 3 0x9C 0x01 0x00 "PU11_VR"
        wrapper i2c_master_read 3 0x94 0x01 0x00 "PU624_VR"
        wrapper i2c_master_read 3 0xD0 0x01 0x00 "U487_EUSB_REPEATER"
        ;;
      2)
        wrapper i2c_master_read 3 0xB8 0x01 0x00 "PU626_VR"
        wrapper i2c_master_read 3 0xBC 0x01 0x00 "PU11_VR"
        wrapper i2c_master_read 3 0xB4 0x01 0x00 "PU624_VR"
        wrapper i2c_master_read 3 0xD0 0x01 0x00 "U487_EUSB_REPEATER"
        ;;
    esac

    log_message "============= [Bus 8A / 9A] ==========="
    # U773 ZORA VR mux itself: write control 0x00 (all channels off) then read it back.
    # Each PU7/PU8/PU9 read below selects its own channel again.
    wrapper i2c_master_read 9 0xE6 0x01 0x00 "U773_ZORA_VR_MUX"
    case "$vr_vendor_type" in
      0)
        wrapper i2c_master_read 8 0xD0 0x01 0x00 "PU10_ZORA00_VR"
        wrapper i2c_mux_vr_read 9 0xC4 0x04 0x00 "PU7_ZORA11_VR"
        wrapper i2c_mux_vr_read 9 0xC8 0x02 0x00 "PU8_ZORA10_VR"
        wrapper i2c_mux_vr_read 9 0xCC 0x01 0x00 "PU9_ZORA01_VR"
        ;;
      1)
        wrapper i2c_master_read 8 0x90 0x01 0x00 "PU10_ZORA00_VR"
        wrapper i2c_mux_vr_read 9 0x84 0x04 0x00 "PU7_ZORA11_VR"
        wrapper i2c_mux_vr_read 9 0x88 0x02 0x00 "PU8_ZORA10_VR"
        wrapper i2c_mux_vr_read 9 0x8C 0x01 0x00 "PU9_ZORA01_VR"
        ;;
      2)
        wrapper i2c_master_read 8 0xE0 0x01 0x00 "PU10_ZORA00_VR"
        wrapper i2c_mux_vr_read 9 0xEC 0x04 0x00 "PU7_ZORA11_VR"
        wrapper i2c_mux_vr_read 9 0xE8 0x02 0x00 "PU8_ZORA10_VR"
        wrapper i2c_mux_vr_read 9 0xE4 0x01 0x00 "PU9_ZORA01_VR"
        ;;
    esac

    log_message "============= [Bus 10A] ==========="
    wrapper i2c_master_read 10 0x2E 0x01 0x00 "PU82_UBC1"
    wrapper i2c_master_read 10 0x34 0x01 0x00 "PU83_UBC2"

    log_message "============= [Bus 11A] ==========="
    wrapper i2c_master_read 11 0x4C 0x01 0x37 "MMC_CPLD"

    if [[ $board_type == 11 ]]; then
      log_message "============= [EVB only: Bus 1A] ==========="
      # P3V3_OSFP is always MPS (0xFA), it does not follow the VR vendor type.
      wrapper i2c_master_read 1 0xFA 0x01 0x00 "PU200000_OSFP_P3V3"
      wrapper i2c_master_read 1 0x44 0x01 0x00 "U200145_PCA6416"
      wrapper i2c_master_read 1 0x48 0x01 0x00 "U200070_PCA6416"
      wrapper i2c_master_read 1 0x72 0x01 0x00 "U200051_PCA6416"
      wrapper i2c_master_read 1 0x76 0x01 0x00 "U200053_PCA6416"

      log_message "============= [EVB only: Bus 2A] ==========="
      wrapper i2c_master_read 2 0x40 0x01 0x00 "U200146_TCAL6408"
      wrapper i2c_master_read 2 0x42 0x01 0x00 "U200120_TCAL6408"
      wrapper i2c_master_read 2 0x44 0x01 0x00 "U200060_TCAL6408"

      log_message "============= [EVB only: Bus 2A CLK] ==========="
      # U200045 shares the EN_MMC_CLKGEN_SW_R switch with U86 (sb-in CLK_PATH_U86)
      if clk_path_select u86; then
        wrapper i2c_master_read 2 0x12 0x01 0x00 "U200045_100M_CLK_GEN"
        wrapper i2c_master_read 2 0xA0 0x04 0x00 "U200046_CLK_FW_EEPROM"
      else
        log_message "${Warning}Open U200045 clock path failed; skipping U200045 and its EEPROM.${NoColor}"
        stress_fail_flag=1
      fi
      clk_path_close
    fi
  done

  if [[ $stress_fail_flag -ne 0 ]]; then
    log_message "${Error}One or more stress tests failed.${NoColor}"
    return 1
  fi

  return 0
}

main "$@"
main_rc=$?

restore_clk_path_once
restore_sensor_polling_once
if [ $sensor_polling_restore_failed -eq 1 ] && [ $main_rc -eq 0 ]; then
  main_rc=1
fi

if [ $main_rc -ne 0 ]; then
  log_message "${Error} Script failed with code ${main_rc}.${NoColor}"
else
  log_message "${Info} Script finished successfully.${NoColor}"
fi

exit $main_rc
