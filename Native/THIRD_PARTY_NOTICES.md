# naru studio

The application links Cap’n Proto 1.6.1 (MIT) and Zstandard 1.5.7 (BSD 3-Clause) statically. It reads BZip2 through the system library on macOS. Build-time Cereal types are generated from the openpilot and opendbc schemas. The corresponding notices are in the licenses folder in the application’s Resources.

Sparkle 2.11.0 is distributed as a framework. See Sparkle-LICENSE alongside this notice.

Python and its Cap’n Proto and compression modules are used for development tests. They are not required to run the app.
