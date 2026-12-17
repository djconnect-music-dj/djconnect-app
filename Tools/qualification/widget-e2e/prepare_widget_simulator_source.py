"""Inject the Apple transport fixture into a disposable Apple source copy."""

from pathlib import Path
import argparse
import plistlib

ADAPTER = Path(__file__).with_name("SimulatorWidgetAdapter.swift")
MARKER = ".djconnect-widget-simulator-source"


def prepare(source: Path) -> None:
    if not (source / MARKER).is_file() or any(
        (directory / ".git").exists() for directory in (source, *source.parents)
    ):
        raise ValueError("the destination must be a marked, disposable source copy")

    core = source / "Sources/DJConnectCore/DJConnectWidgetOnlineRead.swift"
    app = source / "Apps/DJConnectIOS/DJConnectIOSApp.swift"
    core_text = core.read_text()
    root_view = source / "Sources/DJConnectUI/DJConnectRootView.swift"
    info = source / "Apps/DJConnectIOS/Info.plist"
    metadata = plistlib.loads(info.read_bytes())
    widget_info = source / "Apps/DJConnectTrackInsightWidgets/Info.plist"
    widget_metadata = plistlib.loads(widget_info.read_bytes())
    app_text = app.read_text()
    view_text = root_view.read_text()
    core_marker = "    public static func read() async -> Result {\n"
    view_marker = "        .onOpenURL { url in\n"
    model_marker = "    private static func makeModel() -> DJConnectAppModel {\n"
    if (core_text.count(core_marker) != 1 or view_text.count(view_marker) != 1
            or app_text.count(model_marker) != 1 or "DJCONNECT_SIMULATED_WIDGET_E2E" in core_text + app_text + view_text):
        raise ValueError("source changed or simulator adapter already present")

    core_text = core_text.replace(core_marker, core_marker + """        #if targetEnvironment(simulator) && DJCONNECT_SIMULATED_WIDGET_E2E
        return await DJConnectSimulatorWidgetAdapter.read()
        #else
""", 1)
    read_end = "        } catch { return .unconfirmed }\n    }"
    if core_text.count(read_end) != 1:
        raise ValueError("online read method changed")
    core_text = core_text.replace(read_end, read_end[:-5] + "        #endif\n    }", 1)
    view_text = view_text.replace("import Network\n", """import Network
#if targetEnvironment(simulator) && DJCONNECT_SIMULATED_WIDGET_E2E
import WidgetKit
#endif
""", 1)
    view_text = view_text.replace(view_marker, view_marker + """            #if targetEnvironment(simulator) && DJCONNECT_SIMULATED_WIDGET_E2E
            if DJConnectSimulatorWidgetAdapter.acceptsReload(url) {
                WidgetCenter.shared.reloadTimelines(ofKind: DJConnectSessionSurfaceSnapshot.widgetKind)
                return
            }
            #endif
""", 1)
    app_text = app_text.replace(model_marker, model_marker + """        #if targetEnvironment(simulator) && DJCONNECT_SIMULATED_WIDGET_E2E
        let defaults = UserDefaults(suiteName: "dev.djconnect.widget-simulator.e2e")!
        defaults.set(true, forKey: "DJConnectWelcomeSeen")
        return DJConnectAppModel(defaults: defaults,
            tokenStore: DJConnectInMemoryTokenStore(), startBackgroundTasks: false)
        #else
""", 1)
    model_end = """
    private static func launchArgumentValue(named name: String, arguments: [String]) -> String? {"""
    if app_text.count(model_end) != 1:
        raise ValueError("app model factory end changed")
    pos = app_text.index(model_end)
    close = app_text.rfind("\n    }", 0, pos)
    if close < 0:
        raise ValueError("app model factory close not found")
    app_text = app_text[:close] + "\n        #endif" + app_text[close:]
    core.write_text(core_text + "\n" + ADAPTER.read_text())
    app.write_text(app_text)
    root_view.write_text(view_text)
    metadata["DJConnectSimulatorWidgetE2E"] = True
    info.write_bytes(plistlib.dumps(metadata, sort_keys=False))
    widget_metadata.setdefault("NSAppTransportSecurity", {})["NSAllowsLocalNetworking"] = True
    widget_info.write_bytes(plistlib.dumps(widget_metadata, sort_keys=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("disposable_source", type=Path)
    prepare(parser.parse_args().disposable_source.resolve())
