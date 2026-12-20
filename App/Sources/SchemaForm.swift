import SwiftUI
import TeapotCore
import UniformTypeIdentifiers

/// Form generated from the operation's parameters and request body schema.
struct SchemaFormView: View {
    @Environment(Workspace.self) private var workspace
    @Bindable var session: OperationSession

    var body: some View {
        let errors = session.validation
        let ctx = FormContext(session: session, errors: errors)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(OpenAPIParameter.Location.allCases, id: \.self) { location in
                    let params = session.operation.parameters(in: location)
                    if !params.isEmpty {
                        FormSectionHeader(title: Self.title(location), detail: nil)
                        ForEach(params) { p in
                            if let schema = p.schema {
                                SchemaField(ctx: ctx, name: p.name, schema: schema, path: p.id, required: p.required,
                                            depth: 0, description: p.description, placeholder: p.exampleValue?.plainText,
                                            deprecated: p.deprecated)
                            } else {
                                SchemaField(ctx: ctx, name: p.name, schema: Schema(), path: p.id, required: p.required,
                                            depth: 0, description: p.description, placeholder: nil, deprecated: p.deprecated)
                            }
                        }
                    }
                }
                if let body = session.operation.requestBody {
                    bodySection(body, ctx: ctx)
                }
                if session.operation.parameters.isEmpty && session.operation.requestBody == nil {
                    Text("This operation has no parameters and no request body.")
                        .foregroundStyle(.secondary)
                        .padding(16)
                }
            }
            .padding(.bottom, 16)
        }
    }

    static func title(_ location: OpenAPIParameter.Location) -> String {
        switch location {
        case .path: "Path parameters"
        case .query: "Query parameters"
        case .header: "Headers"
        case .cookie: "Cookies"
        }
    }

    @ViewBuilder
    private func bodySection(_ body: OpenAPIRequestBody, ctx: FormContext) -> some View {
        let media = session.generator.mediaType(session.state)
        FormSectionHeader(title: "Body" + (body.required ? " *" : ""), detail: nil) {
            if body.content.count > 1 {
                Picker("Content type", selection: Binding(
                    get: { media?.contentType ?? "" },
                    set: { session.state.bodyContentType = $0 }
                )) {
                    ForEach(body.content, id: \.contentType) { Text($0.contentType).tag($0.contentType) }
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            } else if let media {
                Text(media.contentType).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let schema = media?.schema, let name = schema.refName {
                Text(name)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color(nsColor: Theme.variable))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color(nsColor: Theme.variable).opacity(0.12), in: .rect(cornerRadius: 4))
            }
            if let media, !media.allExamples.isEmpty {
                Menu("Fill from example") {
                    ForEach(media.allExamples, id: \.name) { ex in
                        Button(ex.summary ?? ex.name) {
                            if let v = ex.value { session.generator.applyBodyExample(v, to: &session.state) }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .controlSize(.small)
            }
        }
        if let errors = ctx.errors["body"] {
            Text(errors.joined(separator: "; ")).font(.caption).foregroundStyle(.orange).padding(.horizontal, 16)
        }
        if let media {
            if media.schema == nil || OperationRequestGenerator.bodyKind(media.contentType) == .raw {
                TextEditor(text: ctx.binding("body"))
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 160)
                    .padding(.horizontal, 12)
                Text(media.schema?.format == "binary" ? "Raw body text. To send a file, use the .http tab: `< ./path/to/file`." : "Raw body")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)
            } else if let schema = media.schema {
                let kind = OperationRequestGenerator.fieldKind(schema)
                if kind == .object && !schema.hasAlternatives && !schema.properties.isEmpty {
                    ObjectFields(ctx: ctx, schema: schema, path: "body", depth: 0)
                } else {
                    SchemaField(ctx: ctx, name: "body", schema: schema, path: "body", required: body.required,
                                depth: 0, description: body.description, placeholder: nil, deprecated: false)
                }
            }
        }
    }
}

/// What field views need: the session (for bindings) and the validation result.
@MainActor
struct FormContext {
    let session: OperationSession
    let errors: [String: [String]]

    static func isRequiredMessage(_ m: String) -> Bool { m == "required" || m == "required property is missing" }

    func binding(_ path: String) -> Binding<String> {
        let session = session
        return Binding(
            get: { session.state.values[path] ?? "" },
            set: { session.state.values[path] = $0.isEmpty ? nil : $0; session.savedNote = nil }
        )
    }
}

struct FormSectionHeader<Accessory: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder var accessory: Accessory

    init(title: String, detail: String?, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            accessory
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

/// The properties of an object schema as rows.
struct ObjectFields: View {
    let ctx: FormContext
    let schema: Schema
    let path: String
    let depth: Int

    var body: some View {
        ForEach(schema.properties.filter { !$0.schema.readOnly }, id: \.name) { p in
            SchemaField(ctx: ctx, name: p.name, schema: p.schema, path: path + "." + p.name,
                        required: schema.isRequired(p.name), depth: depth, description: p.schema.description,
                        placeholder: nil, deprecated: p.schema.deprecated)
        }
        if schema.properties.isEmpty || isMap {
            MapFields(ctx: ctx, path: path, depth: depth)
        }
    }

    private var isMap: Bool {
        if case .schema = schema.additionalProperties { return true }
        return false
    }
}

/// One field: label column (name, type, description) + input column; objects, arrays and
/// `oneOf` render nested rows below.
struct SchemaField: View {
    let ctx: FormContext
    let name: String
    let schema: Schema
    let path: String
    let required: Bool
    let depth: Int
    let description: String?
    let placeholder: String?
    let deprecated: Bool
    var onRemove: (() -> Void)?

    static let maxDepth = 8

    var body: some View {
        let kind = OperationRequestGenerator.fieldKind(schema)
        VStack(alignment: .leading, spacing: 0) {
            if schema.hasAlternatives {
                row { alternativesPicker }
                let index = min(ctx.session.state.choices[path] ?? 0, schema.alternatives.count - 1)
                if depth < Self.maxDepth {
                    nested(schema.merged(withAlternative: index))
                }
            } else {
                switch kind {
                case .object:
                    row {
                        HStack {
                            Text(objectSummary).font(.caption).foregroundStyle(.tertiary)
                            Spacer()
                            if let onRemove { removeButton(onRemove) }
                        }
                    }
                    if depth < Self.maxDepth {
                        ObjectFields(ctx: ctx, schema: schema, path: path, depth: depth + 1)
                    } else {
                        Text("… nested too deeply — edit in the .http tab").font(.caption).foregroundStyle(.tertiary)
                            .padding(.leading, indent + 28)
                    }
                case .array:
                    row { arrayHeader }
                    if depth < Self.maxDepth { arrayItems }
                default:
                    row {
                        HStack(spacing: 6) {
                            PrimitiveInput(ctx: ctx, schema: schema, path: path, required: required, placeholder: placeholderText)
                            if let onRemove { removeButton(onRemove) }
                        }
                    }
                }
            }
        }
    }

    private var indent: CGFloat { CGFloat(depth) * 16 }

    /// Label column + input column, separated rows like the Figma form.
    private func row<Input: View>(@ViewBuilder input: () -> Input) -> some View {
        let messages = (ctx.errors[path] ?? []).filter { ctx.session.attemptedSend || !FormContext.isRequiredMessage($0) }
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(name)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: Theme.jsonKey))
                            .strikethrough(deprecated)
                        if required { Text("*").foregroundStyle(.red).font(.callout.weight(.bold)) }
                        Text(schema.typeLabel)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 4))
                            .lineLimit(1)
                    }
                    if let hint = hintText {
                        Text(hintAttributed).font(.caption).foregroundStyle(.secondary).lineLimit(3).help(hint)
                    }
                }
                .padding(.leading, indent)
                .frame(width: 260, alignment: .leading)

                VStack(alignment: .leading, spacing: 3) {
                    input()
                    ForEach(messages, id: \.self) { m in
                        Text(m)
                            .font(.caption)
                            .foregroundStyle(FormContext.isRequiredMessage(m) ? Color.orange : Color.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            Divider().padding(.leading, 16 + indent)
        }
    }

    /// The description as Markdown, the limits (a regex pattern among them) as plain text.
    private var hintAttributed: AttributedString {
        let limits = limitsText
        var out = description.flatMap { $0.isEmpty ? nil : SpecMarkdown.text($0) } ?? AttributedString()
        if let limits { out += AttributedString(out.characters.isEmpty ? limits : " · " + limits) }
        return out
    }

    private var hintText: String? {
        let parts = [description.flatMap { $0.isEmpty ? nil : $0 }, limitsText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var limitsText: String? {
        var limits: [String] = []
        if let m = schema.minimum { limits.append("min \(SpecValue.format(m))") }
        if let m = schema.exclusiveMinimum { limits.append("> \(SpecValue.format(m))") }
        if let m = schema.maximum { limits.append("max \(SpecValue.format(m))") }
        if let m = schema.exclusiveMaximum { limits.append("< \(SpecValue.format(m))") }
        if let m = schema.minLength { limits.append("≥ \(m) chars") }
        if let m = schema.maxLength { limits.append("≤ \(m) chars") }
        if let p = schema.pattern { limits.append(p) }
        return limits.isEmpty ? nil : limits.joined(separator: ", ")
    }

    private var placeholderText: String {
        if let placeholder, !placeholder.isEmpty { return placeholder }
        if let e = schema.example ?? schema.examples.first { return e.plainText }
        switch schema.format {
        case "date-time": return "2026-01-01T12:00:00Z"
        case "date": return "2026-01-01"
        case "uuid": return "uuid"
        case "email": return "name@example.com"
        case "binary": return "./path/to/file"
        default: break
        }
        return schema.nullable ? "empty (or null)" : "empty"
    }

    private var objectSummary: String {
        let n = schema.properties.filter { !$0.schema.readOnly }.count
        return n == 1 ? "1 property" : "\(n) properties"
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless)
            .help("Remove")
    }

    // MARK: oneOf

    private var alternativesPicker: some View {
        let session = ctx.session
        return HStack {
            Picker("Variant", selection: Binding(
                get: { session.state.choices[path] ?? 0 },
                set: { session.state.choices[path] = $0 }
            )) {
                ForEach(schema.alternatives.indices, id: \.self) { i in
                    Text(schema.alternativeLabel(i)).tag(i)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text(schema.oneOf.isEmpty ? "anyOf" : "oneOf").font(.caption).foregroundStyle(.tertiary)
            Spacer()
            if let onRemove { removeButton(onRemove) }
        }
    }

    @ViewBuilder
    private func nested(_ merged: Schema) -> some View {
        switch OperationRequestGenerator.fieldKind(merged) {
        case .object:
            ObjectFields(ctx: ctx, schema: merged, path: path, depth: depth + 1)
        default:
            AnyView(SchemaField(ctx: ctx, name: "value", schema: merged, path: path, required: required,
                                depth: depth + 1, description: nil, placeholder: nil, deprecated: false))
        }
    }

    // MARK: Arrays

    private var arrayHeader: some View {
        let session = ctx.session
        let count = session.state.arrayCounts[path] ?? 0
        return HStack(spacing: 8) {
            Text(count == 1 ? "1 item" : "\(count) items").font(.caption).foregroundStyle(.tertiary)
            Button {
                session.state.appendItem(to: path)
            } label: {
                Label("Add item", systemImage: "plus")
            }
            .linkButtonStyle()
            .font(.caption)
            Spacer()
            if let onRemove { removeButton(onRemove) }
        }
    }

    @ViewBuilder
    private var arrayItems: some View {
        let session = ctx.session
        let count = session.state.arrayCounts[path] ?? 0
        let items = schema.items ?? Schema()
        ForEach(0..<count, id: \.self) { i in
            AnyView(SchemaField(ctx: ctx, name: "[\(i)]", schema: items, path: "\(path)[\(i)]", required: false,
                                depth: depth + 1, description: nil, placeholder: nil, deprecated: false,
                                onRemove: { session.state.removeItem(at: i, of: path) }))
        }
    }
}

/// Key/value rows of a free-form object (`additionalProperties`).
struct MapFields: View {
    let ctx: FormContext
    let path: String
    let depth: Int

    var body: some View {
        let session = ctx.session
        let count = session.state.arrayCounts[path + "{}"] ?? 0
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<count, id: \.self) { i in
                HStack(spacing: 6) {
                    TextField("key", text: ctx.binding("\(path){\(i)}.key"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                    TextField("value", text: ctx.binding("\(path){\(i)}"))
                        .textFieldStyle(.roundedBorder)
                    Button { session.state.removeItem(at: i, of: path, map: true) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Button {
                session.state.appendItem(to: path, map: true)
            } label: {
                Label("Add property", systemImage: "plus")
            }
            .linkButtonStyle()
            .font(.caption)
        }
        .padding(.leading, 16 + CGFloat(depth) * 16 + 28)
        .padding(.trailing, 16)
        .padding(.vertical, 6)
    }
}

/// Input for a primitive value: picker for enums, toggle for booleans, number field with
/// stepper, date / UUID helpers for string formats.
struct PrimitiveInput: View {
    @Environment(Workspace.self) private var workspace
    let ctx: FormContext
    let schema: Schema
    let path: String
    let required: Bool
    let placeholder: String
    @State private var showDate = false
    @State private var date = Date()

    var body: some View {
        let text = ctx.binding(path)
        switch OperationRequestGenerator.fieldKind(schema) {
        case .enumeration:
            enumPicker(text)
        case .boolean:
            HStack(spacing: 6) {
                Toggle("", isOn: Binding(get: { text.wrappedValue == "true" }, set: { text.wrappedValue = $0 ? "true" : "false" }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                Text(text.wrappedValue.isEmpty ? "not sent" : text.wrappedValue)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(text.wrappedValue.isEmpty ? .tertiary : .secondary)
                if !text.wrappedValue.isEmpty, !required {
                    Button { text.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                        .help("Don't send this field")
                }
            }
        case .integer, .number:
            HStack(spacing: 4) {
                field(text)
                if OperationRequestGenerator.fieldKind(schema) == .integer {
                    Stepper("", onIncrement: { step(text, by: 1) }, onDecrement: { step(text, by: -1) })
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        default:
            HStack(spacing: 4) {
                field(text)
                formatAccessory(text)
            }
        }
    }

    private func field(_ text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
    }

    private func step(_ text: Binding<String>, by delta: Int) {
        let current = Int(text.wrappedValue) ?? Int(schema.minimum ?? 0) - (delta > 0 ? 1 : 0) + (delta > 0 ? 0 : 1)
        var next = current + delta
        if let min = schema.minimum { next = max(next, Int(min.rounded(.up))) }
        if let max = schema.maximum { next = min(next, Int(max.rounded(.down))) }
        text.wrappedValue = String(next)
    }

    private func enumPicker(_ text: Binding<String>) -> some View {
        let values = schema.enumValues ?? []
        return Picker("", selection: text) {
            Text(required ? "Choose…" : "— not sent —").tag("")
            ForEach(Array(values.enumerated()), id: \.offset) { i, value in
                if let d = schema.enumDescription(at: i), d != value.plainText {
                    Text("\(value.plainText)  —  \(d)").tag(value.plainText)
                } else {
                    Text(value.plainText).tag(value.plainText)
                }
            }
        }
        .labelsHidden()
        .frame(maxWidth: 360, alignment: .leading)
    }

    @ViewBuilder
    private func formatAccessory(_ text: Binding<String>) -> some View {
        switch schema.format {
        case "uuid":
            Button {
                text.wrappedValue = UUID().uuidString.lowercased()
            } label: { Image(systemName: "wand.and.stars") }
                .buttonStyle(.borderless)
                .help("Generate a UUID (or type {{$uuid}} to get a new one per request)")
        case "date-time", "date":
            Button { showDate.toggle() } label: { Image(systemName: "calendar") }
                .buttonStyle(.borderless)
                .help("Pick a date")
                .popover(isPresented: $showDate) {
                    VStack(alignment: .trailing, spacing: 8) {
                        DatePicker("", selection: $date, displayedComponents: schema.format == "date" ? [.date] : [.date, .hourAndMinute])
                            .datePickerStyle(.graphical)
                            .labelsHidden()
                        Button("Use") {
                            text.wrappedValue = Self.format(date, dateOnly: schema.format == "date")
                            showDate = false
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                    .padding(12)
                }
        case "binary":
            Button("Choose…") {
                workspace.pickFile(types: [.item], message: "Choose a file to send") { url in
                    text.wrappedValue = url.path
                }
            }
            .controlSize(.small)
        case "email":
            Image(systemName: "at").foregroundStyle(.tertiary)
        default:
            EmptyView()
        }
    }

    static func format(_ date: Date, dateOnly: Bool) -> String {
        if dateOnly {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            return f.string(from: date)
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f.string(from: date)
    }
}
