import Foundation

/// Человекочитаемое имя модели Mac: таблица известных идентификаторов, иначе hw.model.
enum DeviceName {
    static let current: String = {
        let model = sysctlString("hw.model") ?? "Mac"
        return table[model] ?? model
    }()

    private static let table: [String: String] = [
        "Mac14,2": "MacBook Air M2", "Mac14,15": "MacBook Air 15 M2",
        "Mac15,12": "MacBook Air M3", "Mac15,13": "MacBook Air 15 M3",
        "Mac16,12": "MacBook Air M4", "Mac16,13": "MacBook Air 15 M4",
        "Mac14,7": "MacBook Pro 13 M2",
        "Mac14,5": "MacBook Pro 14 M2 Max", "Mac14,9": "MacBook Pro 14 M2 Pro",
        "Mac14,6": "MacBook Pro 16 M2 Max", "Mac14,10": "MacBook Pro 16 M2 Pro",
        "Mac15,3": "MacBook Pro 14 M3", "Mac15,6": "MacBook Pro 14 M3 Pro", "Mac15,8": "MacBook Pro 14 M3 Max",
        "Mac15,7": "MacBook Pro 16 M3 Pro", "Mac15,9": "MacBook Pro 16 M3 Max",
        "Mac16,1": "MacBook Pro 14 M4", "Mac16,6": "MacBook Pro 14 M4 Pro", "Mac16,8": "MacBook Pro 14 M4 Max",
        "Mac16,7": "MacBook Pro 16 M4 Pro", "Mac16,5": "MacBook Pro 16 M4 Max",
        "MacBookAir10,1": "MacBook Air M1", "MacBookPro17,1": "MacBook Pro 13 M1",
        "MacBookPro18,3": "MacBook Pro 14 M1 Pro", "MacBookPro18,4": "MacBook Pro 14 M1 Max",
        "MacBookPro18,1": "MacBook Pro 16 M1 Pro", "MacBookPro18,2": "MacBook Pro 16 M1 Max",
        "Macmini9,1": "Mac mini M1", "Mac14,3": "Mac mini M2", "Mac16,10": "Mac mini M4",
        "iMac21,1": "iMac M1", "Mac15,4": "iMac M3",
    ]

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
}
