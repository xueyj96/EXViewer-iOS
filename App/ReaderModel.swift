import SwiftUI
import ExViewerCore

struct ReaderOpeningDetail {
    let detail: GalleryDetail
    let generation: UUID
    let owner: String
    var fetchedAt = Date()

    func isReusable(for reference: GalleryRef, generation: UUID, owner: String) -> Bool {
        detail.gallery.ref == reference && detail.gallery.tagsComplete && !detail.pages.isEmpty &&
            self.generation == generation && self.owner == owner &&
            (0...60).contains(Date().timeIntervalSince(fetchedAt))
    }
}

struct ReaderThumbnailPagination {
    private let reference: GalleryRef
    private let pageSize: Int
    private let continuation: URL

    init?(reference: GalleryRef, firstPages: [GalleryPage], next: URL?) {
        guard !firstPages.isEmpty,
              firstPages.enumerated().allSatisfy({ $0.offset + 1 == $0.element.index }),
              let next, Self.ordinal(of: next, for: reference) == 1 else { return nil }
        self.reference = reference
        pageSize = firstPages.count
        continuation = next
    }

    /// Skip only when a direct read would bypass at least one sequential request.
    /// Page sizes can change with the site's thumbnail settings.
    func jumpURL(to index: Int, after next: URL) -> URL? {
        guard index > 0, let nextOrdinal = Self.ordinal(of: next, for: reference),
              var components = URLComponents(url: continuation, resolvingAgainstBaseURL: false) else { return nil }
        let ordinal = (index - 1) / pageSize
        guard ordinal > nextOrdinal else { return nil }
        components.queryItems = [URLQueryItem(name: "p", value: String(ordinal))]
        return components.url
    }

    private static func ordinal(of url: URL, for reference: GalleryRef) -> Int? {
        guard URLPolicy.continuation(url, from: reference.url), url.fragment == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 1, items[0].name == "p",
              let value = items[0].value, let ordinal = Int(value), ordinal > 0,
              value == String(ordinal) else { return nil }
        return ordinal
    }

    func pages(in detail: GalleryDetail, containing index: Int) -> [GalleryPage]? {
        guard detail.gallery.ref == reference, detail.gallery.tagsComplete,
              detail.pages.contains(where: { $0.index == index }),
              detail.pages.allSatisfy({ page in
                  let url = page.url, path = url.pathComponents
                  return URLPolicy.account(url) && url.host == reference.site.host &&
                      url.query == nil && url.fragment == nil &&
                      path.count == 4 && path[1] == "s" && path[3] == "\(reference.gid)-\(page.index)"
              }) else { return nil }
        return detail.pages
    }
}

@MainActor final class ReaderModel: ObservableObject {
    @Published private(set) var pages: [GalleryPage] = []
    @Published private(set) var singlePageWindows: [[GalleryPage]] = []
    @Published private(set) var total: Int?
    @Published private(set) var next: URL?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    private(set) var restoredPage: (page: GalleryPage, file: URL)?
    private var verifiedTags: [GalleryTag]?
    private var seen = Set<URL>()
    private var context = UUID()
    private var generation: UUID?
    private var owner: String?
    private var metadataDemand: MediaRequestDemand?
    private var thumbnailPagination: (value: ReaderThumbnailPagination, scope: PageReadScope)?
    private let qa: Bool
    private(set) var qaMetadataCalls = 0
    init(qa: Bool = AppMode.qa) { self.qa = qa }
    func cancel() { context = UUID(); generation = nil; owner = nil; loading = false; metadataDemand = nil }
    func promotePendingMetadata() { metadataDemand?.setPriority(.foreground) }
    var hasForegroundMetadataDemand: Bool { metadataDemand?.priority == .foreground }
    func load(gallery: Gallery, offline: Bool, session: SiteSession, library: LibraryStore,
              openingDetail: ReaderOpeningDetail? = nil, resumeAt: Int? = nil,
              repository: MediaRepository = .shared) async {
        unreadableLocalFiles.removeAll()
        cancel(); generation = session.generation; owner = library.owner
        pages = []; seen = []; total = gallery.pages; next = nil; error = nil
        restoredPage = nil; verifiedTags = nil; thumbnailPagination = nil; singlePageWindows = []
        if let record = library.readableDownload(for: gallery) {
            pages = library.downloadedPages(record)
            total = record.total ?? gallery.pages
            if !offline {
                // A parallel download can finish page 3 before page 2. Keep the
                // scroll sequence contiguous; loadMedia still checks every local file.
                pages = Self.contiguousPrefix(pages)
            }
            if let total, record.status == .complete, pages.count == total,
               pages.first?.index == 1, pages.last?.index == total { return }
        }
        if offline {
            if pages.isEmpty {
                let metadata = gallery.tagsComplete ? gallery : (library.download(for: gallery.ref)?.gallery ?? gallery)
                let blocked = TagFilter.decision(tags: metadata.tags, blocked: library.blockedIDs, complete: metadata.tagsComplete) != .visible
                error = blocked ? "画廊已被屏蔽或标签尚未核实" : "本机没有可用的离线副本"
            }
            return
        }
        if qa {
            let fixtures: [GalleryPage]
            if ProcessInfo.processInfo.arguments.contains("--qa-reader-large-window") {
                fixtures = (1...40).map { GalleryPage(index: $0, url: QASamples.image(index: $0)) }
            } else {
                fixtures = QASamples.pages
            }
            total = fixtures.count
            if ProcessInfo.processInfo.arguments.contains("--qa-reader-paging") {
                pages = Array(fixtures.prefix(2)); next = URL(string: "https://exhentai.org/g/1/preview/?p=1")
            } else { pages = fixtures; next = nil }
            return
        }
        let detail = openingDetail.flatMap { opening in
            opening.isReusable(for: gallery.ref, generation: session.generation, owner: library.owner) ? opening.detail : nil
        }
        if pages.isEmpty, let resumeAt {
            let expected = context, scope = session.pageReadScope
            let latest = detail?.gallery ?? gallery
            let blocked = library.blockedIDs
            let permitsReuse = !latest.tagsComplete ||
                TagFilter.decision(tags: latest.tags, blocked: blocked, complete: true) == .visible
            let restored = permitsReuse ? await repository.readerResume(reference: gallery.ref, owner: scope.owner,
                                                                        index: resumeAt, blocked: blocked) : nil
            guard !Task.isCancelled, expected == context,
                  scope == session.pageReadScope, scope.owner == library.owner else { return }
            if let (snapshot, file) = restored,
               TagFilter.decision(tags: snapshot.tags, blocked: library.blockedIDs, complete: true) == .visible,
               let page = snapshot.pages.first(where: { $0.index == resumeAt }),
               latest.pages.map({ $0 >= resumeAt }) ?? true {
                verifiedTags = snapshot.tags
                restoredPage = (page, file)
                total = snapshot.total ?? total
                next = snapshot.next
                let prefix = Self.contiguousPrefix(snapshot.pages)
                pages = prefix
                let sparse = Array(snapshot.pages.dropFirst(prefix.count))
                if !sparse.isEmpty { singlePageWindows = [sparse] }
                if let pagination = ReaderThumbnailPagination(reference: gallery.ref, firstPages: prefix, next: snapshot.next) {
                    thumbnailPagination = (pagination, scope)
                }
                return
            }
        }
        if pages.isEmpty || detail != nil {
            await fetch(url: gallery.ref.url, gallery: gallery, session: session, library: library, openingDetail: detail)
        } else {
            next = gallery.ref.url
        }
    }
    static func contiguousPrefix(_ pages: [GalleryPage]) -> [GalleryPage] {
        for (offset, page) in pages.enumerated() where page.index != offset + 1 {
            return Array(pages.prefix(offset))
        }
        return pages
    }

    func singlePage(at index: Int) -> GalleryPage? {
        pages.first(where: { $0.index == index }) ?? singlePageWindows.reversed().lazy
            .flatMap { $0 }.first(where: { $0.index == index })
    }

    var singlePages: [GalleryPage] {
        guard !singlePageWindows.isEmpty else { return pages }
        var known = Dictionary(singlePageWindows.joined().map { ($0.index, $0) }, uniquingKeysWith: { _, latest in latest })
        for page in pages { known[page.index] = page }
        return known.values.sorted { $0.index < $1.index }
    }

    // A failed manual file must not win again over its online locator on retry.
    private var unreadableLocalFiles = Set<URL>()
    func rejectLocalFile(_ file: URL, for page: GalleryPage) -> Bool {
        guard (!page.url.isFileURL || !pages.contains(page)),
              unreadableLocalFiles.insert(file).inserted else { return false }
        if page.url.isFileURL {
            singlePageWindows = singlePageWindows.map { $0.filter { $0 != page } }.filter { !$0.isEmpty }
        }
        return true
    }

    func localPage(_ index: Int, gallery: Gallery, library: LibraryStore) -> GalleryPage? {
        guard let record = library.readableDownload(for: gallery),
              let saved = library.downloadedPage(index, in: record),
              !unreadableLocalFiles.contains(saved.url) else { return nil }
        return saved
    }

    func useDownloadedSinglePage(_ index: Int, gallery: Gallery, library: LibraryStore) -> Bool {
        guard let saved = localPage(index, gallery: gallery, library: library) else { return false }
        retainSinglePageWindow([saved])
        return true
    }

    func jumpToSinglePage(_ index: Int, gallery: Gallery, session: SiteSession, library: LibraryStore) async -> Bool {
        guard !qa, !loading, let next, let pagination = thumbnailPagination,
              pagination.scope == session.pageReadScope, pagination.scope.owner == library.owner,
              let url = pagination.value.jumpURL(to: index, after: next) else { return false }
        let expected = context
        let demand = MediaRequestDemand(priority: .foreground)
        metadataDemand = demand
        loading = true
        defer {
            if expected == context, metadataDemand === demand { loading = false; metadataDemand = nil }
        }
        do {
            let detail = try await session.galleryDetail(for: gallery.ref, pageURL: url, request: demand).detail
            try Task.checkCancellation()
            guard expected == context, pagination.scope == session.pageReadScope,
                  pagination.scope.owner == library.owner,
                  detail.gallery.pages.map({ index <= $0 }) ?? true,
                  TagFilter.decision(tags: detail.gallery.tags, blocked: library.blockedIDs,
                                     complete: detail.gallery.tagsComplete) == .visible,
                  let window = pagination.value.pages(in: detail, containing: index) else { return false }
            verifiedTags = detail.gallery.tags
            retainSinglePageWindow(window)
            return true
        } catch {
            // The site's paging settings or response may have changed. The
            // caller can still walk the validated sequential continuation.
            return false
        }
    }

    private func retainSinglePageWindow(_ window: [GalleryPage]) {
        singlePageWindows = Array((singlePageWindows + [window]).suffix(2))
    }

    func saveResume(index: Int, file: URL, gallery: GalleryRef, repository: MediaRepository = .shared) {
        guard let owner, let tags = verifiedTags, let page = singlePage(at: index), !page.url.isFileURL else { return }
        let pages = pages.contains(where: { $0.index == index }) ? pages : singlePages.filter { !$0.url.isFileURL }
        let total = total, next = next, date = Date()
        Task {
            await repository.saveReaderResume(reference: gallery, owner: owner, index: index, pages: pages,
                                              total: total, next: next, tags: tags, file: file, at: date)
        }
    }
    func discardRestoredPage(_ page: GalleryPage, file: URL) -> Bool {
        guard restoredPage?.page == page, restoredPage?.file == file else { return false }
        restoredPage = nil
        return true
    }
    func more(gallery: Gallery, session: SiteSession, library: LibraryStore,
              priority: MediaRequestPriority = .foreground, beforeAppending: (() -> Void)? = nil) async {
        guard !loading else { return }
        if qa, next != nil {
            qaMetadataCalls += 1
            let expected = context
            loading = true
            defer { if expected == context { loading = false } }
            if qaMetadataCalls == 1, ProcessInfo.processInfo.arguments.contains("--qa-reader-metadata-failure-once") {
                error = "后续页加载失败"
                return
            }
            if ProcessInfo.processInfo.arguments.contains("--qa-reader-metadata-stall") {
                try? await Task.sleep(nanoseconds: 200_000_000)
                return
            }
            if ProcessInfo.processInfo.arguments.contains("--qa-reader-delay") { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            if let value = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--qa-metadata-ms=") })?.split(separator: "=").last.flatMap({ UInt64($0) }) {
                try? await Task.sleep(nanoseconds: min(value, 15_000) * 1_000_000)
            }
            guard !Task.isCancelled, expected == context, generation == session.generation, owner == library.owner else { return }
            beforeAppending?()
            pages = QASamples.pages; next = nil; error = nil; return
        }
        if let next { await fetch(url: next, gallery: gallery, session: session, library: library, priority: priority, beforeAppending: beforeAppending) }
    }
    private func fetch(url: URL, gallery: Gallery, session: SiteSession, library: LibraryStore,
                       priority: MediaRequestPriority = .foreground, beforeAppending: (() -> Void)? = nil,
                       openingDetail: GalleryDetail? = nil) async {
        guard generation == session.generation, owner == library.owner, !seen.contains(url), seen.count < 100 else { return }
        let current = context, scope = session.pageReadScope
        let demand = MediaRequestDemand(priority: priority)
        metadataDemand = demand
        loading = true
        defer { if current == context { loading = false; if metadataDemand === demand { metadataDemand = nil } } }
        do {
            try Task.checkCancellation()
            let detail: GalleryDetail
            if let openingDetail { detail = openingDetail }
            else { detail = try await session.galleryDetail(for: gallery.ref, pageURL: url, request: demand).detail }
            guard !Task.isCancelled, current == context, scope == session.pageReadScope, owner == library.owner else { return }
            guard TagFilter.decision(tags: detail.gallery.tags, blocked: library.blockedIDs, complete: true) == .visible else { throw ViewerError.invalidQuery("画廊命中屏蔽标签 可在设置调整") }
            verifiedTags = detail.gallery.tags
            if url == gallery.ref.url, let pagination = ReaderThumbnailPagination(reference: gallery.ref, firstPages: detail.pages, next: detail.next) {
                thumbnailPagination = (pagination, scope)
            }
            beforeAppending?()
            seen.insert(url)
            // Prefer online locators for recovery. The loader still checks local bytes first.
            var byIndex = Dictionary(pages.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
            for page in detail.pages where byIndex[page.index]?.url.isFileURL != false {
                byIndex[page.index] = page
            }
            pages = byIndex.values.sorted { $0.index < $1.index }
            total = detail.gallery.pages
            if let candidate = detail.next, seen.contains(candidate) || seen.count >= 100 {
                next = nil
                error = "后续页暂不可用 当前页面保留"
            } else {
                next = detail.next
                error = nil
            }
        } catch is CancellationError { }
        catch { guard !Task.isCancelled, current == context, scope == session.pageReadScope, owner == library.owner else { return }; self.error = ErrorMessages.message(error, fallback: ViewerError.network.localizedDescription) }
    }
}
