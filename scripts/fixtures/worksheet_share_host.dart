import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_pdf_screen.dart';

// Only the app-hosted XCTest builds this entry point. The output uses the
// shipped Flutter channel and the normal iOS AppDelegate registration.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final output = NativeWorksheetOutput();
  const control = MethodChannel('learning_planet/test/worksheet_share');
  control.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'ready':
        return true;
      case 'share':
        final args = call.arguments as Map<Object?, Object?>;
        return output.shareRequest(
          args['bytes'] as Uint8List,
          args['filename'] as String,
          args['request'] as String,
        );
      case 'cancel':
        await output.cancelShare(call.arguments as String);
        return true;
      default:
        throw MissingPluginException();
    }
  });
  runApp(const SizedBox.shrink());
}
