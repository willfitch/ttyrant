import DatabaseDriver
import SwiftUI

/// What comes before the body of a new function or procedure, as fields. They
/// and the statement under them are the same thing: each follows the other.
struct RoutineFields: View {
    let model: RoutineModel

    var body: some View {
        ScrollView {
            if let syntax = model.syntax, let header = model.fields {
                VStack(alignment: .leading, spacing: 10) {
                    fields(syntax, header).disabled(!model.fieldsFollow).opacity(model.fieldsFollow ? 1 : 0.5)
                    if !model.fieldsFollow {
                        Text("The fields wait until the SQL reads as a CREATE FUNCTION or CREATE PROCEDURE statement again.")
                            .foregroundStyle(.orange)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .fixedSize(horizontal: false, vertical: true)
                .autocorrectionDisabled()
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.textColor))
        .background(Color(nsColor: model.background))
    }

    private func fields(_ syntax: RoutineSyntax, _ header: RoutineHeader) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
            GridRow {
                label("Name")
                HStack(spacing: 14) {
                    TextField("Name", text: field(\.name)).frame(width: 260)
                    Picker("Kind", selection: Binding(get: { header.kind }, set: { model.become($0) })) {
                        Text("Function").tag(CatalogObject.Kind.function)
                        Text("Procedure").tag(CatalogObject.Kind.procedure)
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    .labelsHidden()
                    .fixedSize()
                }
            }
            GridRow(alignment: .top) {
                label("Arguments").padding(.top, 5)
                arguments(syntax, header)
            }
            if header.kind == .function {
                GridRow {
                    label("Returns")
                    HStack(spacing: 14) {
                        CollationPicker(
                            name: field(\.returns), names: syntax.returnTypes + types, label: "Returns", placeholder: "Nothing")
                            .frame(width: 260)
                        if syntax.returnsSets {
                            Toggle("A set of rows", isOn: field(\.returnsSet))
                                .disabled(header.returns.isEmpty || header.returns.lowercased().hasPrefix("table"))
                                .fixedSize()
                        }
                    }
                }
            }
            if !syntax.languages.isEmpty {
                GridRow {
                    label("Language")
                    CollationPicker(name: field(\.language), names: syntax.languages, label: "Language", placeholder: "None")
                        .frame(width: 160)
                }
            }
            ForEach(Array(syntax.options.enumerated()), id: \.offset) { place, option in
                if header.kind == .function || !option.isForFunctionsOnly {
                    GridRow {
                        label(option.label)
                        Picker(option.label, selection: choice(place)) {
                            ForEach(Array(option.choices.enumerated()), id: \.offset) { Text($1.label).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
    }

    private func label(_ text: String) -> some View { Text(text).opacity(0.55) }

    private var types: [String] {
        (model.driver?.capabilities).map { $0.columnTypes + $0.otherColumnTypes } ?? []
    }

    @ViewBuilder private func arguments(_ syntax: RoutineSyntax, _ header: RoutineHeader) -> some View {
        let modes = syntax.modes(of: header.kind)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(header.arguments) { argument in
                let place = header.arguments.firstIndex { $0.id == argument.id } ?? 0
                HStack(spacing: 6) {
                    TextField("Name", text: self.argument(argument.id, \.name)).frame(width: 150).fixedSize()
                    CollationPicker(name: self.argument(argument.id, \.type), names: types, label: "Type", placeholder: "Type")
                        .frame(width: 190)
                    if !modes.isEmpty {
                        Picker("Mode", selection: mode(argument.id, modes)) {
                            ForEach(modes, id: \.self) { Text($0) }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                    if syntax.hasDefaults {
                        TextField("No default", text: self.argument(argument.id, \.defaultValue)).frame(width: 130).fixedSize()
                    }
                    IconButton(place: .toolbar, icon: .arrowUp, help: "Move up") { model.edit { $0.arguments.swapAt(place, place - 1) } }
                        .disabled(place == 0)
                    IconButton(place: .toolbar, icon: .arrowDown, help: "Move down") { model.edit { $0.arguments.swapAt(place, place + 1) } }
                        .disabled(place == header.arguments.count - 1)
                    IconButton(place: .toolbar, icon: .subtract, help: "Remove") { model.edit { $0.arguments.removeAll { $0.id == argument.id } } }
                }
            }
            // The sign itself in line with the fields, not the patch around it.
            IconButton(place: .toolbar, icon: .addCircle, help: "Add an argument") { model.addArgument() }.padding(.leading, -5)
        }
    }

    // MARK: Bindings

    private func field<Value: Equatable>(_ path: WritableKeyPath<RoutineHeader, Value>) -> Binding<Value> {
        let empty = RoutineHeader(kind: .function, name: "")
        return Binding(
            get: { (model.fields ?? empty)[keyPath: path] }, set: { value in model.edit { $0[keyPath: path] = value } })
    }

    private func choice(_ place: Int) -> Binding<Int> {
        Binding(get: { model.fields?.options[place] ?? 0 }, set: { value in model.edit { $0.options[place] = value } })
    }

    /// By its id, as a row that is gone can still be asked.
    private func argument(
        _ id: UUID, _ path: WritableKeyPath<RoutineHeader.Argument, String>
    ) -> Binding<String> {
        Binding(
            get: { model.fields?.arguments.first { $0.id == id }?[keyPath: path] ?? "" },
            set: { value in
                model.edit { header in
                    guard let place = header.arguments.firstIndex(where: { $0.id == id }) else { return }
                    header.arguments[place][keyPath: path] = value
                }
            })
    }

    private func mode(_ id: UUID, _ modes: [String]) -> Binding<String> {
        Binding(
            get: { model.fields?.arguments.first { $0.id == id }?.mode ?? modes[0] },
            set: { value in
                model.edit { header in
                    guard let place = header.arguments.firstIndex(where: { $0.id == id }) else { return }
                    // The first is what holds where none is written.
                    header.arguments[place].mode = value == modes[0] ? nil : value
                }
            })
    }
}
