import Foundation

struct ActionCommand {
    let name: String
    var x: Double?
    var y: Double?
    var direction: String?
    var orientation: String?
    var action: String?
    var seconds: Double?
    var distance: Double?
    var text: String?
    var duration: Double?
    var elementId: String?
    var elementType: String?
    var bundleId: String?
    var fast: Bool?
    /// From a person driving the live screen (the /remote page): they see the
    /// result themselves, so the agent safety checks are skipped for speed.
    var manual: Bool?
    var fromX: Double?
    var fromY: Double?
    var toX: Double?
    var toY: Double?
    var scale: Double?
    var velocity: String?
    var matchMode: String?
    var ref: String?
    var fromRef: String?
    var toRef: String?
    var submit: Bool?
    var clear: Bool?
    var country: String?
    var url: String?
    // page_source scoping
    var maxDepth: Int?
    var maxElements: Int?
    var filterType: String?
    var filterLabel: String?
    var filterText: String?
    var includeOverlays: Bool?
    var visibleOnly: Bool?
    var maxChildren: Int?
    /// AX walk budget in milliseconds (`ax_probe`).
    var budgetMS: Int?
    // screenshot encoding
    var format: String?
    var quality: Double?
    // post-action settle check
    var settle: Bool?
    var pages: Int?
    var minLength: Int?
    var maxLength: Int?
    var fresh: Bool?
    var enhanced: Bool?
    var source: String?
    var settleTimeout: Double?
    /// "visible": attach a bounded read of the settled screen to the reply,
    /// saving the caller one page_source round trip.
    var observe: String?
    /// Overrides the settle quiet window for this action (0.2–3s). Expert
    /// knob: too short can miss a late-arriving navigation.
    var quietWindow: Double?
    /// `button`: which frame button, and "down", "up" or "press".
    var button: String?
    var phase: String?
    /// Which coordinate space x/y and friends are in: "display" (the portrait
    /// panel, CoreDevice engine) or nil for the interface (what `screenshot`
    /// shows, the default).
    var space: String?

    init(method: String, params: [String: JSONValue]?) {
        self.name = method
        self.x = params?["x"]?.doubleValue
        self.y = params?["y"]?.doubleValue
        self.direction = params?["direction"]?.stringValue
        self.orientation = params?["orientation"]?.stringValue
        self.action = params?["action"]?.stringValue
        self.seconds = params?["seconds"]?.doubleValue
        self.distance = params?["distance"]?.doubleValue
        self.text = params?["text"]?.stringValue
        self.duration = params?["duration"]?.doubleValue
        self.elementId = params?["element_id"]?.stringValue
        self.elementType = params?["element_type"]?.stringValue
        self.bundleId = params?["bundle_id"]?.stringValue
        self.fast = params?["fast"]?.boolValue
        self.manual = params?["manual"]?.boolValue
        self.fromX = params?["from_x"]?.doubleValue
        self.fromY = params?["from_y"]?.doubleValue
        self.toX = params?["to_x"]?.doubleValue
        self.toY = params?["to_y"]?.doubleValue
        self.scale = params?["scale"]?.doubleValue
        self.velocity = params?["velocity"]?.stringValue
        self.matchMode = params?["match"]?.stringValue
        self.ref = params?["ref"]?.stringValue
        self.fromRef = params?["from_ref"]?.stringValue
        self.toRef = params?["to_ref"]?.stringValue
        self.submit = params?["submit"]?.boolValue
        self.clear = params?["clear"]?.boolValue
        self.format = params?["format"]?.stringValue
        self.quality = params?["quality"]?.doubleValue
        self.country = params?["country"]?.stringValue
        self.url = params?["url"]?.stringValue
        self.settle = params?["settle"]?.boolValue
        self.pages = params?["pages"]?.intValue
        self.minLength = params?["min_length"]?.intValue
        self.maxLength = params?["max_length"]?.intValue
        self.fresh = params?["fresh"]?.boolValue
        self.enhanced = params?["enhanced"]?.boolValue
        self.source = params?["source"]?.stringValue
        self.settleTimeout = params?["settle_timeout"]?.doubleValue
        self.observe = params?["observe"]?.stringValue
        self.quietWindow = params?["quiet_window"]?.doubleValue
        self.button = params?["button"]?.stringValue ?? params?["name"]?.stringValue
        self.phase = params?["phase"]?.stringValue
        self.space = params?["space"]?.stringValue

        self.maxDepth = params?["max_depth"]?.intValue
        self.maxElements = params?["max_elements"]?.intValue
        self.visibleOnly = params?["visible_only"]?.boolValue
        self.maxChildren = params?["max_children"]?.intValue
        self.budgetMS = params?["budget_ms"]?.intValue
        // filter can be a nested object {type,label,text} or top-level keys.
        let filter = params?["filter"]?.objectValue
        self.filterType = filter?["type"]?.stringValue ?? params?["filter_type"]?.stringValue
        self.filterLabel = filter?["label"]?.stringValue ?? params?["filter_label"]?.stringValue
        self.filterText = filter?["text"]?.stringValue ?? params?["filter_text"]?.stringValue
        self.includeOverlays = params?["include_overlays"]?.boolValue
    }
}
