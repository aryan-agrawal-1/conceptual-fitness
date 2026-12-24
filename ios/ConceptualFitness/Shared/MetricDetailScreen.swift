import SwiftUI

enum AsyncLoadState<Value> {
    case loading
    case loaded(Value)
    case failed(String)
}

@MainActor
private final class MetricDetailMemory<Entry>: ObservableObject {
    private var entries: [String: Entry] = [:]

    func entry(for key: String, cached: () -> Entry?) -> Entry? {
        if let entry = entries[key] { return entry }
        let entry = cached()
        entries[key] = entry
        return entry
    }

    func store(_ entry: Entry, for key: String, isVisible: Bool) {
        if isVisible { objectWillChange.send() }
        entries[key] = entry
    }
}

struct MetricDetailScreen<Detail: Decodable, Prepared, Content: View>: View {
    let title: String
    let metricName: String
    let errorTitle: String
    let timeframeAccessibilityLabel: String
    let timeframes: [ScoreTimeframe]
    let client: DashboardAPIClient
    let resource: DetailResource
    let previewDetail: ((ScoreTimeframe) -> Detail)?
    let prepare: (Detail, ScoreTimeframe) -> Prepared
    @ViewBuilder let loadedContent: (Detail, Prepared, ScoreTimeframe) -> Content

    @State private var timeframe: ScoreTimeframe
    @State private var selectedDate: Date
    @State private var failedKey: String?
    @State private var prefetchKey: String?
    @State private var calendarSelection: ScoreCalendarSelection?
    @StateObject private var memory = MetricDetailMemory<(detail: Detail, prepared: Prepared)>()

    init(
        title: String,
        metricName: String,
        errorTitle: String? = nil,
        timeframeAccessibilityLabel: String,
        timeframes: [ScoreTimeframe],
        initialTimeframe: ScoreTimeframe,
        initialSelectedDate: Date = Date(),
        client: DashboardAPIClient,
        resource: DetailResource,
        previewDetail: ((ScoreTimeframe) -> Detail)? = nil,
        prepare: @escaping (Detail, ScoreTimeframe) -> Prepared,
        @ViewBuilder loadedContent: @escaping (Detail, Prepared, ScoreTimeframe) -> Content
    ) {
        self.title = title
        self.metricName = metricName
        self.errorTitle = errorTitle ?? "Could not load \(title)"
        self.timeframeAccessibilityLabel = timeframeAccessibilityLabel
        self.timeframes = timeframes
        self.client = client
        self.resource = resource
        self.previewDetail = previewDetail
        self.prepare = prepare
        self.loadedContent = loadedContent
        _timeframe = State(initialValue: initialTimeframe)
        _selectedDate = State(initialValue: initialSelectedDate)
    }

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    MetricTimeframePicker(
                        selection: $timeframe,
                        timeframes: timeframes,
                        accessibilityLabel: timeframeAccessibilityLabel
                    )
                    ScoreRangeNavigator(
                        timeframe: timeframe,
                        metricName: metricName,
                        selectedDate: $selectedDate,
                        calendarSelection: $calendarSelection
                    )
                    content
                        .id(loadKey)
                        .transition(.identity)
                        .transaction(value: loadKey) { $0.animation = nil }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadKey) {
            await loadDetail()
        }
        .task(id: prefetchKey, priority: .utility) {
            await prefetchOtherTimeframes()
        }
        .refreshable {
            await Task { await loadDetail() }.value
        }
        .sheet(item: $calendarSelection) { selection in
            ScoreCalendarPicker(metricName: metricName, selection: selection) { nextDate in
                selectedDate = nextDate
                calendarSelection = nil
            }
        }
    }

    private var loadKey: String {
        key(for: timeframe)
    }

    private func key(for timeframe: ScoreTimeframe) -> String {
        "\(timeframe.rawValue)-\(ScoreDateFormatters.apiDate.string(from: selectedDate))"
    }

    private func entry(for timeframe: ScoreTimeframe) -> (detail: Detail, prepared: Prepared)? {
        memory.entry(for: key(for: timeframe)) {
            cached(selectedDate, timeframe).map { ($0, prepare($0, timeframe)) }
        }
    }

    private func cached(_ date: Date, _ timeframe: ScoreTimeframe) -> Detail? {
        previewDetail?(timeframe) ?? client.cachedDetail(resource, date: date, timeframe: timeframe)
    }

    private func load(_ date: Date, _ timeframe: ScoreTimeframe) async throws -> Detail {
        if let previewDetail { return previewDetail(timeframe) }
        return try await client.loadDetail(resource, date: date, timeframe: timeframe)
    }

    @ViewBuilder
    private var content: some View {
        if failedKey == loadKey {
            DetailErrorPanel(
                title: errorTitle,
                message: "The backend was unavailable at \(client.baseURL.absoluteString)."
            ) {
                Task { await loadDetail() }
            }
        } else if let entry = entry(for: timeframe) {
            loadedContent(entry.detail, entry.prepared, timeframe)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
        }
    }

    @MainActor
    private func loadDetail() async {
        let requestedKey = loadKey
        let requestedTimeframe = timeframe
        failedKey = nil
        prefetchKey = nil
        do {
            let detail = try await load(selectedDate, requestedTimeframe)
            let isVisible = requestedKey == loadKey
            memory.store((detail, prepare(detail, requestedTimeframe)), for: requestedKey, isVisible: isVisible)
            if isVisible { prefetchKey = requestedKey }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), requestedKey == loadKey else { return }
            failedKey = requestedKey
        }
    }

    @MainActor
    private func prefetchOtherTimeframes() async {
        guard prefetchKey != nil else { return }
        let date = selectedDate
        for other in timeframes where other != timeframe {
            await Task.yield()
            guard !Task.isCancelled else { return }
            guard entry(for: other) == nil else { continue }
            let otherKey = key(for: other)
            guard let detail = try? await load(date, other), !Task.isCancelled else { return }
            memory.store((detail, prepare(detail, other)), for: otherKey, isVisible: false)
        }
    }
}

extension MetricDetailScreen where Prepared == Void {
    init(
        title: String,
        metricName: String,
        timeframeAccessibilityLabel: String,
        timeframes: [ScoreTimeframe],
        initialTimeframe: ScoreTimeframe,
        client: DashboardAPIClient,
        resource: DetailResource,
        @ViewBuilder loadedContent: @escaping (Detail, ScoreTimeframe) -> Content
    ) {
        self.init(
            title: title,
            metricName: metricName,
            timeframeAccessibilityLabel: timeframeAccessibilityLabel,
            timeframes: timeframes,
            initialTimeframe: initialTimeframe,
            client: client,
            resource: resource,
            prepare: { _, _ in }
        ) { detail, _, timeframe in
            loadedContent(detail, timeframe)
        }
    }
}

struct MetricTimeframePicker: View {
    @Binding var selection: ScoreTimeframe
    let timeframes: [ScoreTimeframe]
    let accessibilityLabel: String
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(timeframes) { item in
                let isSelected = item == selection
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { selection = item }
                } label: {
                    Text(item.title)
                        .font(.subheadline.weight(isSelected ? .bold : .medium))
                        .foregroundStyle(HealthTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(HealthTheme.raised)
                                    .matchedGeometryEffect(id: "selection", in: pill)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}
