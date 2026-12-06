import AVFoundation
import Foundation
import Combine
import CoreAudio

class MicrophoneService: ObservableObject {
    static let shared = MicrophoneService()
    
    @Published var availableMicrophones: [AudioDevice] = []
    @Published var currentMicrophone: AudioDevice?
    
    /// Connected physical, non-built-in audio devices (inputs *and* outputs).
    /// These are the devices that can trigger a profile; built-in and virtual
    /// devices are left out because they never come and go.
    @Published private(set) var connectedDevices: [ConnectedDevice] = []
    
    /// Ordered profiles: the first one whose trigger device is connected wins.
    @Published private(set) var profiles: [MicProfile] = []
    /// Mic used when no profile matches. nil means the built-in mic.
    @Published private(set) var fallbackMicrophone: AudioDevice?
    
    /// The profile currently deciding the mic (nil: fallback or manual pick).
    @Published private(set) var activeProfile: MicProfile?
    /// One line on how the current mic was chosen, for the pickers.
    var selectionStatus: String {
        if manualOverride != nil { return "Manual pick until your setup changes" }
        if let activeProfile { return "Auto: \(label(for: activeProfile.trigger)) connected" }
        return "Auto: default mic"
    }
    /// A mic picked by hand. It holds until the automatic choice changes
    /// (a profile's device comes or goes), its mic disappears, or another mic
    /// is picked.
    @Published private(set) var manualOverride: AudioDevice?
    /// The automatic choice when the manual pick was made. Changes that don't
    /// affect it, such as a monitor sleeping and dropping its HDMI audio
    /// device, keep the manual pick.
    private var manualOverrideBaseline: String?
    
    private var deviceListListener: AudioObjectPropertyListenerBlock?
    
    /// "When `trigger` is connected, use `microphone`."
    struct MicProfile: Identifiable, Equatable, Codable {
        var id = UUID()
        var trigger: ConnectedDevice
        var microphone: AudioDevice
    }
    
    struct ConnectedDevice: Identifiable, Equatable, Codable {
        let id: String   // CoreAudio device UID
        let name: String
        /// What kind of device this is, e.g. "Display (HDMI)" or "USB audio".
        /// Optional so profiles saved before this field existed still load.
        var kind: String? = nil
        
        /// Name plus kind, e.g. "XZ342CK · Display (HDMI)".
        var label: String {
            guard let kind else { return name }
            return "\(name) · \(kind)"
        }
    }
    
    struct AudioDevice: Identifiable, Equatable, Codable {
        let id: String
        let name: String
        let manufacturer: String?
        let isBuiltIn: Bool
        
        static func == (lhs: AudioDevice, rhs: AudioDevice) -> Bool {
            return lhs.id == rhs.id
        }
        
        var displayName: String {
            return name
        }
    }
    
    private init() {
        loadSettings()
        refreshAvailableMicrophones()
        setupDeviceMonitoring()
        updateCurrentMicrophone()
    }
    
    deinit {
        if let listener = deviceListListener {
            var address = Self.devicesAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }
    
    private static var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    
    /// Listen to CoreAudio itself for devices appearing/disappearing. The
    /// AVCaptureDevice connect/disconnect notifications used previously don't
    /// reliably fire for every device (virtual devices, docks, USB audio
    /// interfaces), which left the list stale until the app was restarted.
    private func setupDeviceMonitoring() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshAvailableMicrophones()
            self?.updateCurrentMicrophone()
        }
        deviceListListener = listener
        var address = Self.devicesAddress
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }
    
    func refreshAvailableMicrophones() {
        var microphones: [AudioDevice] = []
        var connected: [ConnectedDevice] = []
        
        for deviceID in Self.allDeviceIDs() {
            guard let uid = Self.stringProperty(kAudioDevicePropertyDeviceUID, of: deviceID),
                  !uid.contains("CADefaultDeviceAggregate"),
                  !Self.isHidden(deviceID) else { continue }
            let name = Self.stringProperty(kAudioObjectPropertyName, of: deviceID) ?? uid
            let transport = Self.transportType(of: deviceID)
            let staticTransports: Set<UInt32> = [
                kAudioDeviceTransportTypeBuiltIn,
                kAudioDeviceTransportTypeVirtual,
                kAudioDeviceTransportTypeAggregate,
                kAudioDeviceTransportTypeAutoAggregate,
                kAudioDeviceTransportTypeUnknown,
            ]
            if !staticTransports.contains(transport) {
                connected.append(ConnectedDevice(id: uid, name: name, kind: Self.deviceKind(transport: transport)))
            }
            
            guard Self.hasInputStreams(deviceID) else { continue }
            microphones.append(AudioDevice(
                id: uid,
                name: name,
                manufacturer: Self.stringProperty(kAudioObjectPropertyManufacturer, of: deviceID),
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn
            ))
        }
        
        if availableMicrophones != microphones || availableMicrophones.map(\.name) != microphones.map(\.name) {
            availableMicrophones = microphones
        }
        if connectedDevices != connected {
            connectedDevices = connected
        }
    }
    
    private var connectedSetup: Set<String> { Set(connectedDevices.map(\.id)) }
    
    private func liveMicrophone(_ device: AudioDevice?) -> AudioDevice? {
        guard let device else { return nil }
        return availableMicrophones.first { $0.id == device.id }
    }
    
    /// The profile that would apply right now, ignoring any manual pick.
    private func matchingProfile() -> MicProfile? {
        let setup = connectedSetup
        return profiles.first { setup.contains($0.trigger.id) && liveMicrophone($0.microphone) != nil }
    }
    
    /// The mic the profiles (or fallback) would choose, ignoring a manual pick.
    private func automaticMicrophone() -> AudioDevice? {
        if let profile = matchingProfile() {
            return liveMicrophone(profile.microphone)
        }
        return liveMicrophone(fallbackMicrophone) ?? getDefaultMicrophone()
    }
    
    private func updateCurrentMicrophone() {
        // A manual pick holds until the automatic choice changes (or its mic
        // vanishes).
        if manualOverride != nil,
           automaticMicrophone()?.id != manualOverrideBaseline || liveMicrophone(manualOverride) == nil {
            manualOverride = nil
        }
        
        let resolved: AudioDevice?
        let profile: MicProfile?
        if let manual = liveMicrophone(manualOverride) {
            resolved = manual
            profile = nil
        } else {
            profile = matchingProfile()
            resolved = automaticMicrophone()
        }
        
        if activeProfile != profile {
            activeProfile = profile
        }
        
        guard resolved != currentMicrophone || resolved?.name != currentMicrophone?.name else { return }
        currentMicrophone = resolved
        let reason = manualOverride != nil ? "manual pick"
            : profile.map { "profile: \($0.trigger.name)" } ?? "default"
        print("Active microphone: \(resolved?.displayName ?? "none") (\(reason))")
        NotificationCenter.default.post(
            name: .microphoneDidChange,
            object: nil,
            userInfo: resolved.map { ["device": $0] }
        )
    }
    
    func isDeviceAvailable(_ device: AudioDevice) -> Bool {
        return availableMicrophones.contains(where: { $0.id == device.id })
    }
    
    func getDefaultMicrophone() -> AudioDevice? {
        if let builtIn = availableMicrophones.first(where: { $0.isBuiltIn }) {
            return builtIn
        }
        return availableMicrophones.first
    }
    
    // MARK: - Picking and profiles
    
    /// Uses `device` for now, until the automatic choice changes or another
    /// mic is picked. Permanent rules live in the profile editor.
    func selectMicrophone(_ device: AudioDevice) {
        let automatic = automaticMicrophone()
        if automatic?.id == device.id {
            // Picking what would be chosen anyway just ends a manual pick.
            manualOverride = nil
        } else {
            manualOverride = device
            manualOverrideBaseline = automatic?.id
        }
        updateCurrentMicrophone()
    }
    
    /// "Always": use `microphone` whenever `trigger` is connected. Updates the
    /// existing profile for that device, or adds a new one at the bottom.
    func saveProfile(trigger: ConnectedDevice, microphone: AudioDevice) {
        if let index = profiles.firstIndex(where: { $0.trigger.id == trigger.id }) {
            profiles[index].microphone = microphone
        } else {
            profiles.append(MicProfile(trigger: trigger, microphone: microphone))
        }
        // A mic tied to a setup shouldn't also be the everywhere-else default
        // (e.g. BlackHole for the dock, built-in mic when undocked).
        if fallbackMicrophone?.id == microphone.id && !microphone.isBuiltIn {
            fallbackMicrophone = nil
        }
        manualOverride = nil
        persist()
        updateCurrentMicrophone()
    }
    
    func addProfile(trigger: ConnectedDevice, microphone: AudioDevice) {
        saveProfile(trigger: trigger, microphone: microphone)
    }
    
    func setProfileMicrophone(_ profileID: UUID, _ microphone: AudioDevice) {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[index].microphone = microphone
        persist()
        updateCurrentMicrophone()
    }
    
    func deleteProfile(_ profileID: UUID) {
        profiles.removeAll { $0.id == profileID }
        persist()
        updateCurrentMicrophone()
    }
    
    func moveProfiles(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { profiles[$0] }
        var remaining = profiles
        for index in source.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = destination - source.filter { $0 < destination }.count
        remaining.insert(contentsOf: moving, at: max(0, min(insertAt, remaining.count)))
        profiles = remaining
        persist()
        updateCurrentMicrophone()
    }
    
    /// The mic used when no profile matches; nil means the built-in mic.
    func setFallbackMicrophone(_ microphone: AudioDevice?) {
        fallbackMicrophone = microphone
        manualOverride = nil
        persist()
        updateCurrentMicrophone()
    }
    
    /// Ends a manual pick and goes back to the automatic choice.
    func clearManualOverride() {
        manualOverride = nil
        updateCurrentMicrophone()
    }
    
    private func persist() {
        let encoder = JSONEncoder()
        AppPreferences.shared.micProfilesData = try? encoder.encode(profiles)
        AppPreferences.shared.selectedMicrophoneData = fallbackMicrophone.flatMap { try? encoder.encode($0) }
    }
    
    private func loadSettings() {
        let decoder = JSONDecoder()
        fallbackMicrophone = AppPreferences.shared.selectedMicrophoneData
            .flatMap { try? decoder.decode(AudioDevice.self, from: $0) }
        profiles = AppPreferences.shared.micProfilesData
            .flatMap { try? decoder.decode([MicProfile].self, from: $0) } ?? []
    }
    
    func getActiveMicrophone() -> AudioDevice? {
        return currentMicrophone
    }
    
    func isActiveMicrophoneBluetooth() -> Bool {
        guard let device = getActiveMicrophone() else { return false }
        return isBluetoothMicrophone(device)
    }
    
    func isActiveMicrophoneRequiresConnection() -> Bool {
        guard let device = getActiveMicrophone() else { return false }
        return isBluetoothMicrophone(device) || isContinuityMicrophone(device)
    }
    
    func isBluetoothMicrophone(_ device: AudioDevice) -> Bool {
        if let avDevice = AVCaptureDevice(uniqueID: device.id) {
            let transportType = avDevice.transportType
            if transportType == 1651275109 {
                return true
            }
        }
        
        let name = device.name.lowercased()
        let id = device.id.lowercased()
        let hasBluetoothInName = name.contains("bluetooth")
        let hasBluetoothInID = id.contains("bluetooth")
        let macAddressPattern = "^[0-9A-Fa-f]{2}-[0-9A-Fa-f]{2}-[0-9A-Fa-f]{2}-[0-9A-Fa-f]{2}-[0-9A-Fa-f]{2}-[0-9A-Fa-f]{2}"
        let hasMACAddress = id.range(of: macAddressPattern, options: .regularExpression) != nil
        
        if hasBluetoothInName || hasBluetoothInID {
            return true
        }
        
        if hasMACAddress {
            let transportType = getTransportType(for: device)
            return transportType == 1651275109
        }
        
        return false
    }
    
    private func getTransportType(for device: AudioDevice) -> Int32 {
        guard let deviceID = getCoreAudioDeviceID(for: device) else { return 0 }
        
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        var transportType: UInt32 = 0
        var propertySize = UInt32(MemoryLayout<UInt32>.size)
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(deviceID),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &transportType
        )
        
        return status == noErr ? Int32(transportType) : 0
    }
    
    func isActiveMicrophoneContinuity() -> Bool {
        guard let device = getActiveMicrophone() else { return false }
        return isContinuityMicrophone(device)
    }
    
    func isContinuityMicrophone(_ device: AudioDevice) -> Bool {
        let name = device.name.lowercased()
        let id = device.id.lowercased()
        let manufacturer = (device.manufacturer ?? "").lowercased()
        let isApple = manufacturer.contains("apple")
        let hasContinuityName = name.contains("continuity") || id.contains("continuity")
        let hasIPhoneName = name.contains("iphone") || id.contains("iphone")
        let hasHandoffName = name.contains("handoff") || id.contains("handoff")
        return isApple && (hasContinuityName || hasIPhoneName || hasHandoffName)
    }
    
    func getAVCaptureDevice() -> AVCaptureDevice? {
        guard let active = getActiveMicrophone() else { return nil }
        return AVCaptureDevice(uniqueID: active.id)
    }
    
    func resetToDefault() {
        setFallbackMicrophone(nil)
    }
    
    #if os(macOS)
    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = devicesAddress
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }
    
    private static func stringProperty(_ selector: AudioObjectPropertySelector, of deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }
    
    private static func uint32Property(_ selector: AudioObjectPropertySelector, of deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    
    private static func transportType(of deviceID: AudioDeviceID) -> UInt32 {
        uint32Property(kAudioDevicePropertyTransportType, of: deviceID) ?? 0
    }
    
    /// Human-readable kind of device for a CoreAudio transport type.
    static func deviceKind(transport: UInt32) -> String? {
        switch transport {
        case kAudioDeviceTransportTypeHDMI: return "Display (HDMI)"
        case kAudioDeviceTransportTypeDisplayPort: return "Display (DisplayPort)"
        case kAudioDeviceTransportTypeUSB: return "USB audio"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt audio"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeFireWire: return "FireWire audio"
        case kAudioDeviceTransportTypePCI: return "PCI audio"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "iPhone (Continuity)"
        default: return nil
        }
    }
    
    /// Label for a profile's trigger, using the live device when connected so
    /// profiles saved without a kind still show one.
    func label(for trigger: ConnectedDevice) -> String {
        (connectedDevices.first { $0.id == trigger.id } ?? trigger).label
    }
    
    private static func isHidden(_ deviceID: AudioDeviceID) -> Bool {
        (uint32Property(kAudioDevicePropertyIsHidden, of: deviceID) ?? 0) != 0
    }
    
    private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr && size > 0
    }
    
    func getCoreAudioDeviceID(for device: AudioDevice) -> AudioDeviceID? {
        var deviceID = device.id as CFString
        var audioDeviceID = AudioDeviceID()
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        
        var translationAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDeviceForUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        var translation = AudioValueTranslation(
            mInputData: &deviceID,
            mInputDataSize: UInt32(MemoryLayout<CFString>.size),
            mOutputData: &audioDeviceID,
            mOutputDataSize: UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        
        propertySize = UInt32(MemoryLayout<AudioValueTranslation>.size)
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &translationAddress,
            0,
            nil,
            &propertySize,
            &translation
        )
        
        return status == noErr ? audioDeviceID : nil
    }
    
    func setAsSystemDefaultInput(_ device: AudioDevice) -> Bool {
        guard let deviceID = getCoreAudioDeviceID(for: device) else {
            return false
        }
        return setSystemDefaultInputDevice(deviceID)
    }
    
    func setSystemDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        var mutableDeviceID = deviceID
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &mutableDeviceID
        )
        
        return status == noErr
    }
    
    func getCurrentSystemDefaultInputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID()
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &deviceID
        )
        
        return status == noErr ? deviceID : nil
    }
    
    func getInputVolume(for deviceID: AudioDeviceID) -> Float? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: 1
        )
        
        var hasProperty = AudioObjectHasProperty(deviceID, &propertyAddress)
        
        if !hasProperty {
            propertyAddress.mElement = kAudioObjectPropertyElementMain
            hasProperty = AudioObjectHasProperty(deviceID, &propertyAddress)
        }
        
        guard hasProperty else {
            return nil
        }
        
        var volume: Float32 = 0.0
        var propertySize = UInt32(MemoryLayout<Float32>.size)
        
        let status = AudioObjectGetPropertyData(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &volume
        )
        
        return status == noErr ? volume : nil
    }
    
    func setInputVolume(_ volume: Float, for deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: 1
        )
        
        var hasProperty = AudioObjectHasProperty(deviceID, &propertyAddress)
        
        if !hasProperty {
            propertyAddress.mElement = kAudioObjectPropertyElementMain
            hasProperty = AudioObjectHasProperty(deviceID, &propertyAddress)
        }
        
        guard hasProperty else {
            return false
        }
        
        var isSettable: DarwinBoolean = false
        var status = AudioObjectIsPropertySettable(deviceID, &propertyAddress, &isSettable)
        
        guard status == noErr, isSettable.boolValue else {
            return false
        }
        
        var mutableVolume = max(0.0, min(1.0, volume))
        status = AudioObjectSetPropertyData(
            deviceID,
            &propertyAddress,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &mutableVolume
        )
        
        return status == noErr
    }
    
    func getInputVolume(for device: AudioDevice) -> Float? {
        guard let deviceID = getCoreAudioDeviceID(for: device) else {
            return nil
        }
        return getInputVolume(for: deviceID)
    }
    
    func setInputVolume(_ volume: Float, for device: AudioDevice) -> Bool {
        guard let deviceID = getCoreAudioDeviceID(for: device) else {
            return false
        }
        return setInputVolume(volume, for: deviceID)
    }
    
    func getInputChannelCount(for device: AudioDevice) -> Int {
        guard let deviceID = getCoreAudioDeviceID(for: device) else { return 1 }
        
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        var propertySize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &propertyAddress, 0, nil, &propertySize)
        guard sizeStatus == noErr, propertySize > 0 else { return 1 }
        
        let bufferListRawPointer = UnsafeMutableRawPointer.allocate(byteCount: Int(propertySize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bufferListRawPointer.deallocate() }
        
        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &propertySize, bufferListRawPointer)
        guard status == noErr else { return 1 }
        
        let bufferList = bufferListRawPointer.assumingMemoryBound(to: AudioBufferList.self)
        let bufferCount = Int(bufferList.pointee.mNumberBuffers)
        
        var totalChannels = 0
        withUnsafeMutablePointer(to: &bufferList.pointee.mBuffers) { firstBufferPtr in
            let buffers = UnsafeMutableBufferPointer<AudioBuffer>(start: firstBufferPtr, count: bufferCount)
            for buffer in buffers {
                totalChannels += Int(buffer.mNumberChannels)
            }
        }
        
        return max(totalChannels, 1)
    }
    #endif
}

extension Notification.Name {
    static let microphoneDidChange = Notification.Name("microphoneDidChange")
}

