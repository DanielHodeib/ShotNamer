import Foundation
import ShotNamerCore

TextRecognizer.runHelperIfRequested(CommandLine.arguments) // OCR helper mode: prints JSON and exits, no UI
TextRecognizer.helperExecutable = Bundle.main.executableURL
ShotNamerApp.main()
