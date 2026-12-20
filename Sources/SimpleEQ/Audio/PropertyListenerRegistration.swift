import CoreAudio
import Dispatch
import Synchronization

/// 後で外す CoreAudio のプロパティ監視。
/// Swift から渡したブロックは、解除が成功を返しても外れないため、関数ポインタの形で登録する (実機で確認)。
final class PropertyListenerRegistration: @unchecked Sendable {
    private struct Entry {
        let queue: DispatchQueue
        let handler: @Sendable () -> Void
    }

    private struct Table {
        var nextKey: UInt = 1
        var entries: [UInt: Entry] = [:]
    }

    // clientData はポインタではなく表の鍵。解除と行き違った通知は、表に無ければ何もしない。
    private static let table = Mutex(Table())

    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        let key = UInt(bitPattern: clientData)
        guard let entry = PropertyListenerRegistration.table.withLock({ $0.entries[key] }) else { return noErr }
        entry.queue.async(execute: entry.handler)
        return noErr
    }

    let objectID: AudioObjectID
    private let key: UInt?
    private let registeredAddresses: [AudioObjectPropertyAddress]
    private let removed = Mutex(false)

    private init(objectID: AudioObjectID, key: UInt?, registeredAddresses: [AudioObjectPropertyAddress]) {
        self.objectID = objectID
        self.key = key
        self.registeredAddresses = registeredAddresses
    }

    /// HAL に登録しない。テストの代役が返すためのもの。
    convenience init(unregisteredObjectID objectID: AudioObjectID) {
        self.init(objectID: objectID, key: nil, registeredAddresses: [])
    }

    /// 登録できたアドレスだけを覚える。1 つも登録できなければ nil。
    static func add(
        objectID: AudioObjectID, addresses: [AudioObjectPropertyAddress],
        queue: DispatchQueue, handler: @escaping @Sendable () -> Void
    ) -> PropertyListenerRegistration? {
        // 表のロックを持ったまま HAL を呼ばない。HAL は配信の終わりを待つことがあり、配信中の proc がロックを待つと止まる。
        let key = table.withLock { table -> UInt in
            let key = table.nextKey
            table.nextKey &+= 1
            if table.nextKey == 0 { table.nextKey = 1 }
            table.entries[key] = Entry(queue: queue, handler: handler)
            return key
        }
        let clientData = UnsafeMutableRawPointer(bitPattern: key)
        let registered = addresses.filter { address in
            var address = address
            return AudioObjectAddPropertyListener(objectID, &address, proc, clientData) == noErr
        }
        guard !registered.isEmpty else {
            _ = table.withLock { $0.entries.removeValue(forKey: key) }
            return nil
        }
        return PropertyListenerRegistration(objectID: objectID, key: key, registeredAddresses: registered)
    }

    func remove() {
        let alreadyRemoved = removed.withLock { removed -> Bool in
            defer { removed = true }
            return removed
        }
        guard !alreadyRemoved, let key else { return }
        _ = Self.table.withLock { $0.entries.removeValue(forKey: key) }
        let clientData = UnsafeMutableRawPointer(bitPattern: key)
        for address in registeredAddresses {
            var address = address
            AudioObjectRemovePropertyListener(objectID, &address, Self.proc, clientData)
        }
    }
}
