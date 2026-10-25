import Foundation

/// Optional fields tolerate titles with incomplete catalog metadata.
struct CatalogMetadata: Decodable, Sendable {
    struct Name: Decodable, Sendable { let name: String }
    struct Credits: Decodable, Sendable { let cast: [Person]?; let crew: [Person]? }
    struct Person: Decodable, Sendable {
        struct Role: Decodable, Sendable { let character: String? }
        struct Job: Decodable, Sendable { let job: String? }
        let name: String
        let profile_path: String?
        let character: String?
        let roles: [Role]?
        let job: String?
        let jobs: [Job]?
        var description: String {
            character ?? roles?.compactMap(\.character).joined(separator: ", ") ?? job ?? jobs?.compactMap(\.job).joined(separator: ", ") ?? ""
        }
        var artwork: URL? { profile_path.flatMap { URL(string: "https://image.tmdb.org/t/p/w185\($0)") } }
    }
    let overview: String?
    let tagline: String?
    let genres: [Name]?
    let runtime: Int?
    let episode_run_time: [Int]?
    let number_of_seasons: Int?
    let number_of_episodes: Int?
    let status: String?
    let vote_average: Double?
    let vote_count: Int?
    let spoken_languages: [Name]?
    let production_countries: [Name]?
    let production_companies: [Name]?
    let created_by: [Name]?
    let credits: Credits?
    let aggregate_credits: Credits?
    var cast: [Person] { (aggregate_credits ?? credits)?.cast ?? [] }
    var crew: [Person] { (aggregate_credits ?? credits)?.crew ?? [] }
}
