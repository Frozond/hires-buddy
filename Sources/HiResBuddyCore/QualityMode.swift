import LDACEncoder

/// LDAC quality: chosen by the user, or picked from the link's health by Sony's ABR (`LDACABR`).
public enum QualityMode: Equatable, Hashable, Codable, Sendable {
    case manual(LDACQuality)
    case auto
}
