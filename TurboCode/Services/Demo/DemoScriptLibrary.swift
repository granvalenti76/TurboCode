import Foundation

/// The scripted sessions offered under Developer ▸ Demo Sessions.
///
/// Each script tells one complete coding story (plan, explore, edit, verify,
/// commit) on a fictional project, so a recording shows every timeline
/// widget in context. Text is English because recordings are published.
/// Workspace roots point at a folder that does not exist on purpose: see
/// `DemoScript`.
nonisolated enum DemoScriptLibrary {
    static let all: [DemoScript] = [offlineWeatherCache, flakyAsyncTest, asyncNetworkingMigration, studioLandingPage, studioResearchReport]

    // MARK: - 1. Offline cache for a SwiftUI app

    static let offlineWeatherCache: DemoScript = {
        let tasks = [
            "Map the forecast data flow",
            "Add a disk-backed ForecastCache",
            "Serve cached data when offline",
            "Cover the cache with tests",
            "Build, test, and commit"
        ]
        let title = "Offline forecasts"
        return DemoScript(
            id: "offline-weather-cache",
            title: "Offline forecasts for Skyline",
            workspaceRoot: "/Users/demo/Developer/Skyline",
            steps: [
                .user("Skyline shows an empty screen when the Mac is offline. Cache the last forecast on disk and show it with a \"Last updated\" label when the network is unavailable."),
                .reasoning("The user wants an offline fallback. First I need to find where forecasts are fetched and how the view model publishes them. Then a small cache type behind the service, so views do not change much."),
                .taskList(title: title, steps: tasks, completed: 0),
                .tool(name: "list_workspace", summary: "Listing Skyline/Sources", seconds: 0.8),
                .listing(path: "Sources", entries: [
                    .directory("Models"),
                    .directory("Services"),
                    .directory("ViewModels"),
                    .directory("Views"),
                    .file("SkylineApp.swift", bytes: 812)
                ]),
                .tool(name: "grep", summary: "Searching for \"fetchForecast\"", seconds: 0.9),
                .tool(name: "read_file", summary: "Reading Services/ForecastService.swift", seconds: 0.7),
                .tool(name: "read_file", summary: "Reading ViewModels/ForecastViewModel.swift", seconds: 0.7),
                .assistant("`ForecastService` fetches from the API and `ForecastViewModel` publishes the result. There is no persistence, so a failed request leaves the view empty. I'll add a small `ForecastCache` actor and let the service fall back to it."),
                .taskList(title: title, steps: tasks, completed: 1),
                .tool(name: "edit_file", summary: "Creating Services/ForecastCache.swift", seconds: 1.2),
                .edit([DemoFileEdit(path: "Sources/Services/ForecastCache.swift", original: nil, modified: forecastCacheSource)]),
                .taskList(title: title, steps: tasks, completed: 2),
                .tool(name: "edit_file", summary: "Editing Services/ForecastService.swift", seconds: 1.0),
                .edit([
                    DemoFileEdit(path: "Sources/Services/ForecastService.swift", original: forecastServiceBefore, modified: forecastServiceAfter),
                    DemoFileEdit(path: "Sources/Views/ForecastView.swift", original: forecastViewBefore, modified: forecastViewAfter)
                ]),
                .taskList(title: title, steps: tasks, completed: 3),
                .tool(name: "edit_file", summary: "Creating Tests/ForecastCacheTests.swift", seconds: 1.0),
                .edit([DemoFileEdit(path: "Tests/ForecastCacheTests.swift", original: nil, modified: forecastCacheTests)]),
                .taskList(title: title, steps: tasks, completed: 4),
                .tool(name: "xcode_project", summary: "Building scheme Skyline", seconds: 2.6),
                .tool(name: "xcode_project", summary: "Running ForecastCacheTests", seconds: 2.0),
                .tool(name: "git", summary: "git status", seconds: 0.6),
                .gitStatus(branch: "feature/offline-forecasts", files: [
                    GitStatusFileChange(path: "Sources/Services/ForecastCache.swift", additions: 34, deletions: 0),
                    GitStatusFileChange(path: "Sources/Services/ForecastService.swift", additions: 9, deletions: 2),
                    GitStatusFileChange(path: "Sources/Views/ForecastView.swift", additions: 6, deletions: 0),
                    GitStatusFileChange(path: "Tests/ForecastCacheTests.swift", additions: 21, deletions: 0)
                ]),
                .tool(name: "git", summary: "git commit", seconds: 0.8),
                .gitCommit(message: "Show the last cached forecast when offline", branch: "feature/offline-forecasts"),
                .taskList(title: title, steps: tasks, completed: tasks.count),
                .assistant("""
                Done. Skyline now keeps the last forecast on disk and shows it when the network is unavailable.

                - **`ForecastCache`** is an actor that writes JSON to Application Support, so reads and writes never race.
                - **`ForecastService`** saves every successful response and falls back to the cache on a network error.
                - **`ForecastView`** shows "Last updated …" when the data is not live.

                The build succeeds and the 3 new tests pass. Committed on `feature/offline-forecasts`.
                """)
            ]
        )
    }()

    // MARK: - 2. Flaky async test

    static let flakyAsyncTest: DemoScript = {
        let tasks = [
            "Reproduce the failure",
            "Find the race",
            "Fix the ordering",
            "Run the suite 50 times"
        ]
        let title = "Flaky upload test"
        return DemoScript(
            id: "flaky-async-test",
            title: "Fix a flaky test in Courier",
            workspaceRoot: "/Users/demo/Developer/Courier",
            steps: [
                .user("`UploadQueueTests.retriesFailedUploadsInOrder` fails about one run in ten on CI. Can you find out why and fix it?"),
                .taskList(title: title, steps: tasks, completed: 0),
                .tool(name: "swift_package_manager", summary: "swift test --filter UploadQueueTests (×20)", seconds: 2.8),
                .assistant("Reproduced: 3 failures in 20 runs. The test expects uploads `[a, b, c]` but sometimes sees `[a, c, b]`."),
                .taskList(title: title, steps: tasks, completed: 1),
                .tool(name: "read_file", summary: "Reading Sources/Courier/UploadQueue.swift", seconds: 0.8),
                .reasoning("`retry(_:)` starts a new unstructured `Task` for every failed upload. Two retries scheduled close together can run in any order, so the queue order depends on the scheduler. The test is right; the queue is wrong. Retries should go back through the same serial path as new uploads."),
                .assistant("Found it. `retry(_:)` launches each retry in its own `Task`, so two retries can finish out of order. I'll route retries through the queue's existing serial `enqueue` instead."),
                .taskList(title: title, steps: tasks, completed: 2),
                .tool(name: "edit_file", summary: "Editing Sources/Courier/UploadQueue.swift", seconds: 1.0),
                .edit([DemoFileEdit(path: "Sources/Courier/UploadQueue.swift", original: uploadQueueBefore, modified: uploadQueueAfter)]),
                .taskList(title: title, steps: tasks, completed: 3),
                .tool(name: "swift_package_manager", summary: "swift test --filter UploadQueueTests (×50)", seconds: 3.2),
                .tool(name: "swift_package_manager", summary: "swift test", seconds: 2.0),
                .tool(name: "git", summary: "git status", seconds: 0.5),
                .gitStatus(branch: "fix/upload-retry-order", files: [
                    GitStatusFileChange(path: "Sources/Courier/UploadQueue.swift", additions: 4, deletions: 5)
                ]),
                .taskList(title: title, steps: tasks, completed: tasks.count),
                .assistant("""
                Fixed. Retries now go through `enqueue(_:)`, the same serial path as new uploads, so their order is deterministic.

                - Before: 3 failures in 20 runs.
                - After: 0 failures in 50 runs, and the full suite passes (128 tests).

                I didn't commit yet. Want me to commit on `fix/upload-retry-order`?
                """),
                .user("Yes, commit it."),
                .tool(name: "git", summary: "git commit", seconds: 0.8),
                .gitCommit(message: "Keep upload retries in queue order", branch: "fix/upload-retry-order"),
                .assistant("Committed on `fix/upload-retry-order`.")
            ]
        )
    }()

    // MARK: - 3. Async networking migration

    static let asyncNetworkingMigration: DemoScript = {
        let tasks = [
            "Inventory completion-handler APIs",
            "Add async APIClient.send",
            "Migrate AccountsRepository",
            "Migrate TransactionsRepository",
            "Remove the old callbacks",
            "Build and test"
        ]
        let title = "Async networking"
        return DemoScript(
            id: "async-networking-migration",
            title: "Move Ledger networking to async/await",
            workspaceRoot: "/Users/demo/Developer/Ledger",
            steps: [
                .user("Ledger's networking still uses completion handlers. Migrate `APIClient` and the repositories to async/await, keep the public behavior the same, and make sure everything builds."),
                .reasoning("This touches several files. A plan first, then a map of every completion-handler call site, so nothing is left half-migrated. The two repositories are independent, so one of them can go to a delegate while I do the other."),
                .taskList(title: title, steps: tasks, completed: 0),
                .tool(name: "swift_workspace_map", summary: "Mapping Swift declarations", seconds: 1.4),
                .tool(name: "grep", summary: "Searching for \"completion: @escaping\"", seconds: 0.9),
                .assistant("There are 7 completion-handler methods: 2 in `APIClient`, 3 in `AccountsRepository`, 2 in `TransactionsRepository`. Views call only the repositories, so the change stays below the view layer."),
                .taskList(title: title, steps: tasks, completed: 1),
                .tool(name: "edit_file", summary: "Editing Sources/Networking/APIClient.swift", seconds: 1.2),
                .edit([DemoFileEdit(path: "Sources/Networking/APIClient.swift", original: apiClientBefore, modified: apiClientAfter)]),
                .taskList(title: title, steps: tasks, completed: 2),
                .tool(name: "delegate_task", summary: "Delegating: migrate TransactionsRepository", seconds: 1.0),
                .tool(name: "edit_file", summary: "Editing Sources/Data/AccountsRepository.swift", seconds: 1.2),
                .edit([DemoFileEdit(path: "Sources/Data/AccountsRepository.swift", original: accountsBefore, modified: accountsAfter)]),
                .taskList(title: title, steps: tasks, completed: 3),
                .tool(name: "delegate_task", summary: "Delegate finished: TransactionsRepository migrated", seconds: 1.6),
                .edit([DemoFileEdit(path: "Sources/Data/TransactionsRepository.swift", original: transactionsBefore, modified: transactionsAfter)]),
                .taskList(title: title, steps: tasks, completed: 4),
                .tool(name: "grep", summary: "Searching for remaining callbacks", seconds: 0.7),
                .taskList(title: title, steps: tasks, completed: 5),
                .tool(name: "xcode_project", summary: "Building scheme Ledger", seconds: 2.8),
                .assistant("The build reports one error: `AccountListViewModel` still calls the old `loadAccounts(completion:)`. Fixing that call site."),
                .tool(name: "edit_file", summary: "Editing Sources/ViewModels/AccountListViewModel.swift", seconds: 0.9),
                .edit([DemoFileEdit(path: "Sources/ViewModels/AccountListViewModel.swift", original: accountListBefore, modified: accountListAfter)]),
                .tool(name: "xcode_project", summary: "Building scheme Ledger", seconds: 2.2),
                .tool(name: "xcode_project", summary: "Running LedgerTests", seconds: 2.4),
                .tool(name: "git", summary: "git status", seconds: 0.5),
                .gitStatus(branch: "refactor/async-networking", files: [
                    GitStatusFileChange(path: "Sources/Networking/APIClient.swift", additions: 8, deletions: 13),
                    GitStatusFileChange(path: "Sources/Data/AccountsRepository.swift", additions: 4, deletions: 9),
                    GitStatusFileChange(path: "Sources/Data/TransactionsRepository.swift", additions: 4, deletions: 8),
                    GitStatusFileChange(path: "Sources/ViewModels/AccountListViewModel.swift", additions: 4, deletions: 8)
                ]),
                .tool(name: "git", summary: "git commit", seconds: 0.8),
                .gitCommit(message: "Migrate networking to async/await", branch: "refactor/async-networking"),
                .taskList(title: title, steps: tasks, completed: tasks.count),
                .assistant("""
                Ledger's networking is now async/await end to end.

                | Area | Before | After |
                | --- | --- | --- |
                | `APIClient` | 2 callback methods | 1 generic `send(_:)` |
                | Repositories | 5 callback methods | 5 `async throws` methods |
                | Call sites | nested closures | `Task` + `await` in view models |

                A delegate migrated `TransactionsRepository` while I did `AccountsRepository`. The build succeeds, all 212 tests pass, and the change is committed on `refactor/async-networking`.
                """)
            ]
        )
    }()
}

// MARK: - File contents shown in the review sheet

nonisolated private extension DemoScriptLibrary {
    static let forecastCacheSource = """
    import Foundation

    /// Stores the last successful forecast so Skyline can show it offline.
    actor ForecastCache {
        struct Entry: Codable {
            let forecast: Forecast
            let savedAt: Date
        }

        private let fileURL: URL

        init(directory: URL = .applicationSupportDirectory) {
            fileURL = directory.appending(path: "forecast-cache.json")
        }

        func save(_ forecast: Forecast) throws {
            let entry = Entry(forecast: forecast, savedAt: .now)
            let data = try JSONEncoder().encode(entry)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        }

        func load() -> Entry? {
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return try? JSONDecoder().decode(Entry.self, from: data)
        }
    }
    """

    static let forecastServiceBefore = """
    struct ForecastService {
        let client: WeatherClient

        func fetchForecast(for city: City) async throws -> ForecastResult {
            let forecast = try await client.forecast(latitude: city.latitude, longitude: city.longitude)
            return ForecastResult(forecast: forecast, isLive: true)
        }
    }
    """

    static let forecastServiceAfter = """
    struct ForecastService {
        let client: WeatherClient
        let cache: ForecastCache

        func fetchForecast(for city: City) async throws -> ForecastResult {
            do {
                let forecast = try await client.forecast(latitude: city.latitude, longitude: city.longitude)
                try? await cache.save(forecast)
                return ForecastResult(forecast: forecast, isLive: true)
            } catch let error as URLError {
                guard let entry = await cache.load() else { throw error }
                return ForecastResult(forecast: entry.forecast, isLive: false, savedAt: entry.savedAt)
            }
        }
    }
    """

    static let forecastViewBefore = """
    struct ForecastView: View {
        let result: ForecastResult

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                CurrentConditionsView(forecast: result.forecast)
                HourlyStripView(hours: result.forecast.hourly)
            }
        }
    }
    """

    static let forecastViewAfter = """
    struct ForecastView: View {
        let result: ForecastResult

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                CurrentConditionsView(forecast: result.forecast)
                HourlyStripView(hours: result.forecast.hourly)
                if !result.isLive, let savedAt = result.savedAt {
                    Label("Last updated \\(savedAt, format: .relative(presentation: .named))", systemImage: "wifi.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
    """

    static let forecastCacheTests = """
    import Testing
    @testable import Skyline

    @Suite("Forecast cache")
    struct ForecastCacheTests {
        @Test func savedForecastLoadsBack() async throws {
            let cache = ForecastCache(directory: .temporaryDirectory.appending(path: UUID().uuidString))
            try await cache.save(.sample)
            #expect(await cache.load()?.forecast == .sample)
        }

        @Test func emptyCacheReturnsNil() async {
            let cache = ForecastCache(directory: .temporaryDirectory.appending(path: UUID().uuidString))
            #expect(await cache.load() == nil)
        }

        @Test func offlineFetchFallsBackToCache() async throws {
            let service = ForecastService.offline(cached: .sample)
            let result = try await service.fetchForecast(for: .rome)
            #expect(result.isLive == false)
        }
    }
    """

    static let uploadQueueBefore = """
    actor UploadQueue {
        private var pending: [Upload] = []

        func enqueue(_ upload: Upload) {
            pending.append(upload)
            drainIfIdle()
        }

        func retry(_ upload: Upload) {
            Task {
                try await Task.sleep(for: backoff(for: upload))
                await self.enqueue(upload)
            }
        }
    }
    """

    static let uploadQueueAfter = """
    actor UploadQueue {
        private var pending: [Upload] = []

        func enqueue(_ upload: Upload) {
            pending.append(upload)
            drainIfIdle()
        }

        /// Retries go back through `enqueue` in the order they failed, so a
        /// short backoff can never overtake an earlier retry.
        func retry(_ upload: Upload) {
            pending.append(upload.delayed(by: backoff(for: upload)))
            drainIfIdle()
        }
    }
    """

    static let apiClientBefore = """
    final class APIClient {
        func get(_ path: String, completion: @escaping (Result<Data, Error>) -> Void) {
            let request = makeRequest(path, method: "GET")
            session.dataTask(with: request) { data, response, error in
                if let error { return completion(.failure(error)) }
                guard let data else { return completion(.failure(APIError.empty)) }
                completion(.success(data))
            }.resume()
        }

        func post(_ path: String, body: Data, completion: @escaping (Result<Data, Error>) -> Void) {
            var request = makeRequest(path, method: "POST")
            request.httpBody = body
            session.dataTask(with: request) { data, _, error in
                if let error { return completion(.failure(error)) }
                completion(.success(data ?? Data()))
            }.resume()
        }
    }
    """

    static let apiClientAfter = """
    final class APIClient {
        /// One entry point for every request; decoding stays with the caller.
        func send<Response: Decodable>(_ endpoint: Endpoint<Response>) async throws -> Response {
            let (data, response) = try await session.data(for: endpoint.request(baseURL: baseURL))
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw APIError.status((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            return try decoder.decode(Response.self, from: data)
        }
    }
    """

    static let accountsBefore = """
    struct AccountsRepository {
        let client: APIClient

        func loadAccounts(completion: @escaping (Result<[Account], Error>) -> Void) {
            client.get("/accounts") { result in
                completion(result.flatMap { data in
                    Result { try JSONDecoder().decode([Account].self, from: data) }
                })
            }
        }
    }
    """

    static let accountsAfter = """
    struct AccountsRepository {
        let client: APIClient

        func loadAccounts() async throws -> [Account] {
            try await client.send(.accounts)
        }
    }
    """

    static let transactionsBefore = """
    struct TransactionsRepository {
        let client: APIClient

        func loadTransactions(for account: Account.ID, completion: @escaping (Result<[Transaction], Error>) -> Void) {
            client.get("/accounts/\\(account)/transactions") { result in
                completion(result.flatMap { data in
                    Result { try JSONDecoder().decode([Transaction].self, from: data) }
                })
            }
        }
    }
    """

    static let transactionsAfter = """
    struct TransactionsRepository {
        let client: APIClient

        func loadTransactions(for account: Account.ID) async throws -> [Transaction] {
            try await client.send(.transactions(for: account))
        }
    }
    """

    static let accountListBefore = """
    @Observable
    final class AccountListViewModel {
        var accounts: [Account] = []
        var error: Error?

        func load() {
            repository.loadAccounts { [weak self] result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let accounts): self?.accounts = accounts
                    case .failure(let error): self?.error = error
                    }
                }
            }
        }
    }
    """

    static let accountListAfter = """
    @MainActor
    @Observable
    final class AccountListViewModel {
        var accounts: [Account] = []
        var error: Error?

        func load() async {
            do {
                accounts = try await repository.loadAccounts()
            } catch {
                self.error = error
            }
        }
    }
    """
}
