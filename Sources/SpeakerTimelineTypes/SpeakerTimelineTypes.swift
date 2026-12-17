import Foundation

public struct SpeakerSample: Codable, Equatable, Sendable {
    public var t: Double
    public var name: String?
    public var conf: Double
    public var how: String
    public var reason: String
    public init(t: Double, name: String?, conf: Double, how: String = "border", reason: String) {
        self.t = t; self.name = name; self.conf = conf; self.how = how; self.reason = reason
    }
    public var valid: Bool { t.isFinite && t >= 0 && conf.isFinite && (0...1).contains(conf)
        && ["border", "speaker-view"].contains(how) && (name?.count ?? 0) <= 1024 && reason.count <= 256 }
    enum CodingKeys: String, CodingKey { case t, name, conf, how, reason }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(t, forKey: .t); try c.encode(name, forKey: .name); try c.encode(conf, forKey: .conf)
        try c.encode(how, forKey: .how); try c.encode(reason, forKey: .reason)
    }
}

public struct SpeakerDocument: Codable {
    public let schema: Int
    public let app: String
    public let samples: [SpeakerSample]
}
