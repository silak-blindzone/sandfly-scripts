local manifest = {
  id = 'call-volume',
  name = 'Call volume fix',
  version = '1.2',
  author = 'Silak',
  description = 'For Bluetooth headphones, where the speech of the screen reader can turn very quiet until the volume is moved up and back, in calls or right after the headphones connect. A few seconds after a call starts on Bluetooth, it moves the call volume up and back itself and says so. The command Fix quiet speech, in the SandFly menu, does the same at any time: in a call it moves the call volume, otherwise the volume of the screen reader. Before and after each fix, when a call starts, ends or moves to or from Bluetooth, and when Bluetooth headphones connect or disconnect, it writes the state of the sound to its log, so that the cause can be found.',
  minApiVersion = 5,
  testedApiVersion = 7,
  permissions = { 'input', 'java', 'speech' },
  settings = {
    { key = 'autoFix', type = 'switch', title = 'Fix by itself in Bluetooth calls', default = true },
    { key = 'delay', type = 'number', title = 'Seconds before the fix', summary = '5 by default', default = 5 },
    { key = 'announce', type = 'switch', title = 'Say when it fixes the volume', default = true },
  },
  commands = {
    { id = 'fix', title = 'Fix quiet speech', menu = true },
  },
}

local tr = sf._

local TalkBackService = java.import('com.google.android.accessibility.talkback.TalkBackService')
local JavaArray = java.import('java.lang.reflect.Array')

-- How often the state of the sound is checked, in milliseconds.
local CHECK_MS = 3000
-- The pause between moving the volume one step and back.
local STEP_MS = 300
-- How long after headphones connect their state is written again, once Android has set them up.
local SETTLED_MS = 5000

-- AudioManager values.
local MODE_IN_CALL = 2
local MODE_IN_COMMUNICATION = 3
local STREAM_VOICE_CALL = 0
local STREAM_ACCESSIBILITY = 10
local ADJUST_LOWER = -1
local ADJUST_RAISE = 1
local GET_DEVICES_OUTPUTS = 2

local MODES = { [0] = 'normal', [1] = 'ringtone', [2] = 'in call', [3] = 'in communication' }

-- The streams written to the log.
local STREAMS = {
  { 'call', 0 }, { 'system', 1 }, { 'ring', 2 }, { 'media', 3 }, { 'alarm', 4 },
  { 'notification', 5 }, { 'dtmf', 8 }, { 'accessibility', 10 },
}
-- The streams whose loudness in decibels on the device in use is written too.
local STREAMS_DB = { { 'media', 3 }, { 'accessibility', 10 } }

-- AudioDeviceInfo types.
local DEVICES = {
  [1] = 'earpiece', [2] = 'speaker', [3] = 'wired headset', [4] = 'wired headphones',
  [7] = 'Bluetooth call (SCO)', [8] = 'Bluetooth media (A2DP)', [22] = 'USB headset',
  [26] = 'Bluetooth LE headset', [27] = 'Bluetooth LE speaker', [30] = 'Bluetooth LE broadcast',
}
local BLUETOOTH_CALL = { [7] = true, [26] = true }
local BLUETOOTH_OUTPUT = { [7] = true, [8] = true, [26] = true, [27] = true, [30] = true }

local function audio()
  local context = TalkBackService:getInstance()
  if context == nil then return nil end
  return context:getSystemService('audio')
end

-- The type of the device that the call uses, or nil. Android 12 and later tell it; before that,
-- whether Bluetooth SCO is on.
local function callDevice(am)
  local ok, device = pcall(function() return am:getCommunicationDevice() end)
  if ok then
    if device == nil then return nil end
    return device:getType()
  end
  local okSco, sco = pcall(function() return am:isBluetoothScoOn() end)
  if okSco and sco then return 7 end
  return nil
end

-- The type of the first Bluetooth media output that is connected, or the speaker.
local function outputType(am)
  local ok, kind = pcall(function()
    local devices = am:getDevices(GET_DEVICES_OUTPUTS)
    for i = 0, JavaArray:getLength(devices) - 1 do
      local kind = JavaArray:get(devices, i):getType()
      if BLUETOOTH_OUTPUT[kind] and kind ~= 7 then return kind end
    end
    return 2
  end)
  if ok then return kind end
  return 2
end

-- The Bluetooth outputs that are connected, as one line such as "WF-1000XM5 (Bluetooth media
-- (A2DP))", or nil if there are none.
local function bluetoothOutputs(am)
  local ok, text = pcall(function()
    local devices = am:getDevices(GET_DEVICES_OUTPUTS)
    local names = {}
    for i = 0, JavaArray:getLength(devices) - 1 do
      local device = JavaArray:get(devices, i)
      local kind = device:getType()
      if BLUETOOTH_OUTPUT[kind] then
        names[#names + 1] = string.format('%s (%s)', tostring(device:getProductName()),
          DEVICES[kind] or ('type ' .. kind))
      end
    end
    table.sort(names)
    if #names == 0 then return nil end
    return table.concat(names, ', ')
  end)
  if ok then return text end
  return nil
end

local function isCall(am)
  local mode = am:getMode()
  return mode == MODE_IN_CALL or mode == MODE_IN_COMMUNICATION
end

-- The state of the sound as one line for the log.
local function describe(am)
  local parts = { 'mode ' .. (MODES[am:getMode()] or tostring(am:getMode())) }
  local device = callDevice(am)
  parts[#parts + 1] = 'call device ' .. (device and (DEVICES[device] or ('type ' .. device)) or 'none')
  parts[#parts + 1] = 'Bluetooth ' .. (bluetoothOutputs(am) or 'none')
  for _, stream in ipairs(STREAMS) do
    local ok, text = pcall(function()
      local muted = am:isStreamMute(stream[2]) and ' muted' or ''
      return string.format('%s %d/%d%s', stream[1], am:getStreamVolume(stream[2]),
        am:getStreamMaxVolume(stream[2]), muted)
    end)
    if ok then parts[#parts + 1] = text end
  end
  local kind = outputType(am)
  for _, stream in ipairs(STREAMS_DB) do
    local ok, text = pcall(function()
      local db = am:getStreamVolumeDb(stream[2], am:getStreamVolume(stream[2]), kind)
      return string.format('%s %.1f dB on %s', stream[1], db, DEVICES[kind] or ('type ' .. kind))
    end)
    if ok then parts[#parts + 1] = text end
  end
  local okSpatial, spatial = pcall(function()
    return 'spatial audio ' .. (am:getSpatializer():isEnabled() and 'on' or 'off')
  end)
  if okSpatial then parts[#parts + 1] = spatial end
  return table.concat(parts, ', ')
end

local function note(event, am)
  sf.log.info(event .. ': ' .. describe(am))
end

-- Moves the volume of a stream one step and back, as the volume keys do by hand. At the top, it
-- goes down first, so that the volume ends where it was.
local function nudge(am, stream)
  local volume = am:getStreamVolume(stream)
  local first, second = ADJUST_RAISE, ADJUST_LOWER
  if volume >= am:getStreamMaxVolume(stream) then
    first, second = ADJUST_LOWER, ADJUST_RAISE
  end
  am:adjustStreamVolume(stream, first, 0)
  sf.sleep(STEP_MS)
  am:adjustStreamVolume(stream, second, 0)
end

-- In a call, moves the call volume; otherwise the volume of the screen reader.
local function fix(byItself)
  local am = audio()
  if am == nil then return end
  local call = isCall(am)
  if byItself and not call then return end
  local before = byItself and 'Before the fix by itself' or 'Before the fix'
  note(before .. (call and ' in a call' or ' outside a call'), am)
  nudge(am, call and STREAM_VOICE_CALL or STREAM_ACCESSIBILITY)
  sf.sleep(STEP_MS)
  note('After the fix', am)
  if not byItself or sf.settings.get('announce') ~= false then
    sf.speak(tr('Volume fixed'), { interrupt = true })
  end
end

sf.onCommand('fix', function() fix(false) end)

local inCall, onBluetooth = false, false
local headphones = nil

local function fixLater()
  local seconds = tonumber(sf.settings.get('delay')) or 5
  seconds = math.max(1, math.min(60, math.floor(seconds)))
  sf.setTimeout(function()
    local am = audio()
    -- Only while the call is still on Bluetooth.
    if am ~= nil and isCall(am) and BLUETOOTH_CALL[callDevice(am) or 0] then
      fix(true)
    end
  end, seconds * 1000)
end

local function check()
  local ok, failure = pcall(function()
    local am = audio()
    if am == nil then return end
    local call = isCall(am)
    if call ~= inCall then
      inCall = call
      note(call and 'Call started' or 'Call ended', am)
    end
    local bluetooth = call and BLUETOOTH_CALL[callDevice(am) or 0] == true
    if bluetooth ~= onBluetooth then
      onBluetooth = bluetooth
      if call then
        note(bluetooth and 'Call on Bluetooth' or 'Call left Bluetooth', am)
      end
      if bluetooth and sf.settings.get('autoFix') ~= false then fixLater() end
    end
    local outputs = bluetoothOutputs(am)
    if outputs ~= headphones then
      local connected = outputs ~= nil and headphones == nil
      headphones = outputs
      note(outputs and 'Bluetooth headphones: ' .. outputs or 'Bluetooth headphones disconnected', am)
      if connected then
        sf.setTimeout(function()
          local later = audio()
          if later ~= nil then note('Bluetooth headphones settled', later) end
        end, SETTLED_MS)
      end
    end
  end)
  if not ok then sf.log.warn('Checking the sound failed: ' .. tostring(failure)) end
  sf.setTimeout(check, CHECK_MS)
end

check()
