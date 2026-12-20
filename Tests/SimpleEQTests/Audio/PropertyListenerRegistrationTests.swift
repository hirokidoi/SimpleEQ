import CoreAudio
import XCTest
@testable import SimpleEQ

final class PropertyListenerRegistrationTests: XCTestCase {
    private static let devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// このプロセスにだけ見える集約デバイスを作って消し、機器一覧の変更を起こす。音の入出力はしない。
    private func changeDeviceList() throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "com.simpleeq.tests.listener.\(UUID().uuidString)",
            kAudioAggregateDeviceNameKey: "SimpleEQ listener test",
            kAudioAggregateDeviceIsPrivateKey: 1,
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        XCTAssertEqual(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate), noErr)
        guard aggregate != AudioObjectID(kAudioObjectUnknown) else { throw XCTSkip("集約デバイスを作れない環境") }
        XCTAssertEqual(AudioHardwareDestroyAggregateDevice(aggregate), noErr)
    }

    func testHandlerRunsOnTheGivenQueueAndStopsAfterRemoval() throws {
        let queue = DispatchQueue(label: "PropertyListenerRegistrationTests.listener")
        let count = Recorded<Int>(0)
        let delivered = expectation(description: "登録中は通知が届く")
        delivered.assertForOverFulfill = false
        let registration = try XCTUnwrap(PropertyListenerRegistration.add(
            objectID: AudioObjectID(kAudioObjectSystemObject), addresses: [Self.devicesAddress], queue: queue
        ) {
            dispatchPrecondition(condition: .onQueue(queue))
            count.update { $0 += 1 }
            delivered.fulfill()
        })

        try changeDeviceList()
        wait(for: [delivered], timeout: 5)

        registration.remove()
        // 解除の前に起きた変更の分を吐き出してから数え直す。
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}
        count.update { $0 = 0 }

        try changeDeviceList()
        Thread.sleep(forTimeInterval: 1)
        queue.sync {}
        XCTAssertEqual(count.value, 0, "解除の後に起きた変更は届かない")
    }

    func testAddReturnsNilWhenNoAddressCanBeRegistered() {
        let registration = PropertyListenerRegistration.add(
            objectID: AudioObjectID(kAudioObjectUnknown), addresses: [Self.devicesAddress], queue: .main
        ) {}
        XCTAssertNil(registration)
    }

    func testRemovingTwiceIsHarmless() throws {
        let registration = try XCTUnwrap(PropertyListenerRegistration.add(
            objectID: AudioObjectID(kAudioObjectSystemObject), addresses: [Self.devicesAddress], queue: .main
        ) {})
        registration.remove()
        registration.remove()
        PropertyListenerRegistration(unregisteredObjectID: AudioObjectID(kAudioObjectSystemObject)).remove()
    }
}
