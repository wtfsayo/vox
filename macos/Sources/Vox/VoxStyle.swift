import SwiftUI

@MainActor
struct VoxMotion: DynamicProperty {
  @Environment(\.accessibilityReduceMotion) var reduced
  @Environment(\.layoutDirection) private var direction

  private var keyboard: Bool {
    switch NSApp.currentEvent?.type {
    case .keyDown, .keyUp: true
    default: false
    }
  }

  var page: Animation? {
    guard !keyboard else { return nil }
    return reduced ? .easeOut(duration: 0.1) : .timingCurve(0.22, 0.75, 0.18, 1, duration: 0.22)
  }

  var selection: Animation? {
    keyboard ? nil : .easeOut(duration: reduced ? 0.08 : 0.12)
  }

  var rows: Animation? {
    reduced || keyboard ? nil : .easeInOut(duration: 0.18)
  }

  func travel(_ points: CGFloat) -> CGFloat {
    reduced ? 0 : direction == .rightToLeft ? -points : points
  }

  func entrance(from points: CGFloat) -> AnyTransition {
    .opacity.combined(with: .offset(x: travel(points)))
  }
}

extension Color {
  static let voxInk = Color(red: 0.110, green: 0.110, blue: 0.125)
  static let voxInkDark = Color(red: 0.957, green: 0.957, blue: 0.969)
  static let voxInkOnLight = Color(red: 0.098, green: 0.098, blue: 0.106)
  static let voxCoral = Color(red: 1.0, green: 0.408, blue: 0.349)
  static let voxDial = Color(red: 1.0, green: 0.33, blue: 0.27)
  static let voxMeetingDot = Color(red: 0.933, green: 0.243, blue: 0.208)
}

private struct FallbackRecorderActionStyle: ButtonStyle {
  let primary: Bool
  let height: CGFloat
  @Environment(\.colorScheme) private var scheme
  @Environment(\.isEnabled) private var enabled
  @State private var hovering = false

  func makeBody(configuration: Configuration) -> some View {
    let dark = scheme == .dark
    let ink = dark ? Color.voxInkDark : Color.voxInk
    let strength = !enabled ? 0 : configuration.isPressed ? 0.18 : hovering ? 0.09 : 0
    configuration.label
      .font(.system(size: 18, weight: primary ? .semibold : .medium))
      .lineLimit(1).minimumScaleFactor(0.84)
      .padding(.horizontal, 12)
      .frame(maxWidth: .infinity, minHeight: height)
      .foregroundStyle(primary ? (dark ? Color.voxInkOnLight : .white) : Color.primary)
      .background {
        if primary {
          Capsule().fill(ink).opacity(1 - strength)
        } else {
          Capsule().fill(ink.opacity(strength)).voxGlass(radius: 30)
        }
      }
      .contentShape(Capsule())
      .onHover { hovering = $0 }
      .opacity(enabled ? 1 : 0.45)
  }
}

#if compiler(>=6.2)
  @available(macOS 26.0, *)
  private struct RecorderActionStyle: ButtonStyle {
    let primary: Bool
    let height: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
      let dark = scheme == .dark
      let ink = dark ? Color.voxInkDark : Color.voxInk
      configuration.label
        .font(.system(size: 18, weight: primary ? .semibold : .medium))
        .lineLimit(1).minimumScaleFactor(0.84)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: height)
        .foregroundStyle(primary ? (dark ? Color.voxInkOnLight : .white) : Color.primary)
        .glassEffect(
          primary ? .regular.tint(ink).interactive() : .regular.interactive(),
          in: Capsule()
        )
        .contentShape(Capsule())
        .opacity(enabled ? 1 : 0.45)
    }
  }
#endif

extension View {
  @ViewBuilder func voxToolbarButton() -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26, *) {
        buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.extraLarge)
      } else {
        buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.extraLarge)
      }
    #else
      buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.extraLarge)
    #endif
  }

  @ViewBuilder func voxAction(primary: Bool, height: CGFloat = 60) -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        buttonStyle(RecorderActionStyle(primary: primary, height: height))
      } else {
        buttonStyle(FallbackRecorderActionStyle(primary: primary, height: height))
      }
    #else
      buttonStyle(FallbackRecorderActionStyle(primary: primary, height: height))
    #endif
  }

  @ViewBuilder func voxGlass(radius: CGFloat, interactive: Bool = false) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
      } else {
        background(.regularMaterial, in: shape)
      }
    #else
      background(.regularMaterial, in: shape)
    #endif
  }

  @ViewBuilder func voxGlassContainer(spacing: CGFloat = 0) -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        GlassEffectContainer(spacing: spacing) { self }
      } else {
        self
      }
    #else
      self
    #endif
  }

  @ViewBuilder func voxPrimary() -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        buttonStyle(.glassProminent).controlSize(.large)
      } else {
        buttonStyle(.borderedProminent).controlSize(.large)
      }
    #else
      buttonStyle(.borderedProminent).controlSize(.large)
    #endif
  }

  func voxSecondary() -> some View {
    buttonStyle(.bordered).controlSize(.regular)
  }

  func voxSurface() -> some View {
    background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
  }

  func voxTitle() -> some View {
    font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
  }
}
