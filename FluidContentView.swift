import PhotosUI
import SwiftUI

@MainActor
@Observable
final class FluidSettings {
    enum Medium: Int, CaseIterable, Identifiable {
        case ink, smoke, fire
        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .ink: "Ink"
            case .smoke: "Smoke"
            case .fire: "Fire"
            }
        }
    }

    enum TouchMode: Int, CaseIterable, Identifiable {
        case ink, force
        var id: Self { self }
        var title: LocalizedStringResource { self == .ink ? "Ink" : "Force" }
    }

    enum Display: Int, CaseIterable, Identifiable {
        case density, velocity, divergence, pressure, obstacles, temperature
        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .density: "Density"
            case .velocity: "Velocity"
            case .divergence: "Divergence"
            case .pressure: "Pressure"
            case .obstacles: "Obstacles"
            case .temperature: "Temperature"
            }
        }
    }

    var medium: Medium = .smoke
    var touchMode: TouchMode = .ink
    var display: Display = .density
    var color: Color = .white
    var force = 1.0
    var diffusion = 0.0
    var viscosity = 0.0
    var vorticity = 0.3
    var dissipation = 0.97
    var temperature = 1.0
    var blend = true
    var resetCount = 0
    var background: UIImage?
    var backgroundRevision = 0
    var error: String?

    private var archiveURL: URL {
        URL.documentsDirectory.appending(path: "image.archive")
    }

    func selectMedium(_ value: Medium) {
        medium = value
        switch value {
        case .ink:
            dissipation = 1.0
            vorticity = 0
        case .smoke:
            dissipation = 0.97
            vorticity = 0.3
            temperature = 1
        case .fire:
            dissipation = 0.97
            vorticity = 0.5
            temperature = 5
        }
    }

    func restoreBackground() {
        guard FileManager.default.fileExists(atPath: archiveURL.path()) else { return }
        do {
            let data = try Data(contentsOf: archiveURL)
            guard let image = try NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: data) else {
                error = String(localized: "The saved background could not be opened.")
                return
            }
            background = image
            backgroundRevision += 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    func setBackground(_ image: UIImage?) {
        do {
            if let image {
                let data = try NSKeyedArchiver.archivedData(withRootObject: image, requiringSecureCoding: false)
                try data.write(to: archiveURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: archiveURL.path()) {
                try FileManager.default.removeItem(at: archiveURL)
            }
            background = image
            backgroundRevision += 1
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct FluidContentView: View {
    @State private var settings = FluidSettings()
    @State private var showSettings = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let side = min(geometry.size.width, geometry.size.height)
                FluidCanvas(settings: settings, isActive: scenePhase == .active)
                    .frame(width: side, height: side)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            }
            .navigationTitle("Fluid")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset", systemImage: "arrow.counterclockwise") {
                        settings.resetCount += 1
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "slider.horizontal.3") {
                        showSettings = true
                    }
                }
            }
        }
        .task { settings.restoreBackground() }
        .sheet(isPresented: $showSettings) {
            FluidSettingsView(settings: settings)
                .presentationDetents([.medium, .large])
        }
        .alert("Unable to complete action", isPresented: Binding(
            get: { settings.error != nil },
            set: { if !$0 { settings.error = nil } }
        )) {
            Button("OK", role: .cancel) { settings.error = nil }
        } message: {
            Text(settings.error ?? "")
        }
    }
}

struct FluidSettingsView: View {
    @Bindable var settings: FluidSettings
    @State private var photo: PhotosPickerItem?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Simulation") {
                    Picker("Medium", selection: Binding(
                        get: { settings.medium },
                        set: { settings.selectMedium($0) }
                    )) {
                        ForEach(FluidSettings.Medium.allCases) { medium in
                            Text(medium.title).tag(medium)
                        }
                    }
                    Picker("Touch", selection: $settings.touchMode) {
                        ForEach(FluidSettings.TouchMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    ColorPicker("Color", selection: $settings.color, supportsOpacity: false)
                    Toggle("Blend ink", isOn: $settings.blend)
                    Picker("Display", selection: $settings.display) {
                        ForEach(FluidSettings.Display.allCases) { display in
                            Text(display.title).tag(display)
                        }
                    }
                }
                Section("Adjustments") {
                    FluidSlider(title: "Force", value: $settings.force, range: 0...20)
                    FluidSlider(title: "Vorticity", value: $settings.vorticity, range: 0...3)
                    FluidSlider(title: "Dissipation", value: $settings.dissipation, range: 0.7...1)
                    FluidSlider(title: "Temperature", value: $settings.temperature, range: 0...20)
                        .disabled(settings.medium == .ink)
                }
                Section {
                    FluidSlider(title: "Diffusion", value: $settings.diffusion, range: 0...0.01, precision: 4)
                    FluidSlider(title: "Viscosity", value: $settings.viscosity, range: 0...0.01, precision: 4)
                } header: {
                    Text("Legacy Controls")
                } footer: {
                    Text("The current simulation does not apply diffusion or viscosity.")
                }
                Section("Background") {
                    PhotosPicker("Choose Photo", selection: $photo, matching: .images)
                    Button("Clear Background", role: .destructive) {
                        settings.setBackground(nil)
                        photo = nil
                    }
                    .disabled(settings.background == nil)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task(id: photo) {
                guard let photo else { return }
                do {
                    guard let data = try await photo.loadTransferable(type: Data.self),
                          let image = UIImage(data: data) else {
                        settings.error = String(localized: "The selected photo could not be opened.")
                        return
                    }
                    try Task.checkCancellation()
                    settings.setBackground(image)
                } catch is CancellationError {
                } catch {
                    settings.error = error.localizedDescription
                }
            }
        }
    }
}

private struct FluidSlider: View {
    let title: LocalizedStringResource
    @Binding var value: Double
    let range: ClosedRange<Double>
    var precision = 2

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(value, format: .number.precision(.fractionLength(precision)))
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range) { Text(title) }
        }
    }
}
