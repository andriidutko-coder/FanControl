import Foundation
import Security

enum GitHubReportError: LocalizedError {
    case missingToken
    case invalidTokenFormat
    case invalidResponse
    case uploadFailed(Int, String)

    var errorDescription: String? {
        switch self {
        case .missingToken:
            return "Спочатку збережи Fine-grained GitHub token."
        case .invalidTokenFormat:
            return "Потрібен Fine-grained token, який починається з github_pat_."
        case .invalidResponse:
            return "GitHub повернув некоректну відповідь."
        case .uploadFailed(let status, let message):
            return "GitHub HTTP \(status): \(message)"
        }
    }
}

enum GitHubReportTokenStore {
    private static let service = "local.fancontrol.github-reports"
    private static let account = "fine-grained-token"

    static var hasToken: Bool { (try? load()) != nil }

    static func save(_ rawToken: String) throws {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("github_pat_"), token.count > 30 else {
            throw GitHubReportError.invalidTokenFormat
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            attributes.forEach { addQuery[$0.key] = $0.value }
            let status = SecItemAdd(addQuery as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        } else if updateStatus != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
        }
    }

    static func load() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw GitHubReportError.missingToken
        }
        return token
    }
}

enum GitHubReportUploader {
    private static let repository = "andriidutko-coder/FanControl-Reports"

    static func upload(_ report: Data, completion: @escaping (Result<URL, Error>) -> Void) {
        guard report.count <= 2_000_000 else {
            DispatchQueue.main.async {
                completion(.failure(GitHubReportError.uploadFailed(413, "Звіт перевищує 2 МБ.")))
            }
            return
        }

        let token: String
        do {
            token = try GitHubReportTokenStore.load()
        } catch {
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "FanControl-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).json"
        let path = "reports/\(Calendar(identifier: .gregorian).component(.year, from: Date()))/\(filename)"
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/contents/\(path)") else {
            DispatchQueue.main.async { completion(.failure(GitHubReportError.invalidResponse)) }
            return
        }

        let body: [String: String] = [
            "message": "Add FanControl diagnostic report",
            "content": report.base64EncodedString()
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            DispatchQueue.main.async { completion(.failure(GitHubReportError.invalidResponse)) }
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = "PUT"
        request.httpBody = bodyData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FanControl-Diagnostics", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                DispatchQueue.main.async { completion(.failure(GitHubReportError.invalidResponse)) }
                return
            }
            guard http.statusCode == 201,
                  let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let html = object["content"] as? [String: Any],
                  let htmlURL = html["html_url"] as? String,
                  let reportURL = URL(string: htmlURL) else {
                let responseText = data.flatMap { String(data: $0, encoding: .utf8) } ?? "Немає деталей відповіді."
                let safeMessage = String(responseText.prefix(500))
                DispatchQueue.main.async {
                    completion(.failure(GitHubReportError.uploadFailed(http.statusCode, safeMessage)))
                }
                return
            }
            DispatchQueue.main.async { completion(.success(reportURL)) }
        }.resume()
    }
}
