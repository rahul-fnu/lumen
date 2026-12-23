BUILD = .build
SIGN_IDENTITY ?= -
FLAGS = -O3 -DNDEBUG -fvisibility=hidden -isystem $(BUILD)/include
CXXFLAGS += $(FLAGS) -Isrc -std=c++20 -Wall -Wextra
SEARCH_HEADERS = src/search/engine.hpp src/search/usage.hpp src/search/vector.hpp src/models/model.hpp
MODEL_HEADERS = src/models/model.hpp src/models/tokenizer.hpp
COMMON = $(BUILD)/engine.o $(BUILD)/usage.o $(BUILD)/utf8proc.o
OBJECTS = $(COMMON) $(BUILD)/onnx.o
CORE_OBJECTS = $(BUILD)/coreml-engine.o $(BUILD)/coreml-usage.o $(BUILD)/coreml-utf8proc.o $(BUILD)/coreml.o
ifeq ($(shell uname -m),x86_64)
CXXFLAGS += -march=native
endif
APP = Lumen.app/Contents
CORE_APP = Lumen-CoreML.app/Contents
PLIST = src/app/Info.plist
EXTENSIONS = src/extensions/commands.mm src/extensions/chrome/chrome.mm src/extensions/spotify/spotify.mm
UI = src/app/launcher.mm src/app/palette.mm $(EXTENSIONS) src/extensions/spotify/spotify_store.mm
SCRIPTS = src/extensions/chrome/chrome.js src/extensions/spotify/spotify.js
UI_INPUTS = $(UI) src/app/palette.h src/app/session.hpp src/extensions/commands.h \
	src/extensions/spotify/spotify_store.h $(SCRIPTS) $(PLIST) LICENSE
UI_LIBS = -framework AppKit -framework Carbon -framework CoreServices -framework QuartzCore -framework WebKit -framework AuthenticationServices -framework Security -lsqlite3
CORE_TARGET = -mmacosx-version-min=15.0
CORE_FLAGS = -fobjc-arc $(CORE_TARGET) -framework CoreML -framework Foundation
ifeq ($(shell uname -s),Darwin)
LIB = $(BUILD)/lib/libonnxruntime.1.22.0.dylib
RPATH = -Wl,-rpath,@executable_path/lib
all: app
else
LIB = $(BUILD)/lib/libonnxruntime.so.1
RPATH = -Wl,-rpath,'$$ORIGIN/lib'
all: $(BUILD)/lumen
endif

.PHONY: all app model test test-extensions bench bench-names compile-model coreml coreml-bench
$(BUILD)/deps: tools/deps.sh
	bash $< headers
	touch $@

$(BUILD)/ort-deps: tools/deps.sh
	bash $< ort
	touch $@

$(BUILD)/onnx.o: src/models/onnx.cpp $(MODEL_HEADERS) $(BUILD)/deps $(BUILD)/ort-deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/optimize.o: tools/optimize.cpp src/models/model.hpp $(BUILD)/ort-deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/optimize: $(BUILD)/optimize.o $(BUILD)/onnx.o $(BUILD)/utf8proc.o
	$(CXX) $^ $(LIB) $(RPATH) -o $@

model: $(BUILD)/optimize
	bash tools/deps.sh model
	$(BUILD)/optimize
ifeq ($(shell uname -s),Darwin)
	mkdir -p -m 700 "$(HOME)/Library/Application Support/Lumen/native"
	cp $(BUILD)/model/vocab.txt $(BUILD)/model/minilm-int8-v1.ort "$(HOME)/Library/Application Support/Lumen/native/"
endif

$(BUILD)/coreml-utf8proc.o: FLAGS += $(CORE_TARGET)
$(BUILD)/utf8proc.o $(BUILD)/coreml-utf8proc.o: $(BUILD)/deps
	$(CC) $(FLAGS) -c $(BUILD)/include/utf8proc.c -o $@

$(BUILD)/coreml-engine.o $(BUILD)/coreml-usage.o $(BUILD)/coreml-cli.o: CXXFLAGS += $(CORE_TARGET)
$(BUILD)/usage.o $(BUILD)/coreml-usage.o: src/search/usage.cpp src/search/usage.hpp $(BUILD)/deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/engine.o $(BUILD)/coreml-engine.o: src/search/engine.cpp $(SEARCH_HEADERS) $(BUILD)/deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/cli.o $(BUILD)/coreml-cli.o: tests/engine_cli.cpp $(SEARCH_HEADERS) $(BUILD)/deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/lumen: $(OBJECTS) $(BUILD)/cli.o
	$(CXX) $^ $(LIB) $(RPATH) -o $@

test: $(BUILD)/lumen model
	$(BUILD)/lumen test

test-extensions:
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fobjc-arc tests/commands_test.mm $(EXTENSIONS) $(UI_LIBS) -o $(BUILD)/test-extensions
	$(BUILD)/test-extensions

bench: $(BUILD)/lumen model
	$(BUILD)/lumen bench

bench-names: $(BUILD)/lumen
	$(BUILD)/lumen bench-names

app: $(OBJECTS) $(UI_INPUTS)
	mkdir -p $(APP)/MacOS $(APP)/Frameworks $(APP)/Resources
	$(CXX) $(CXXFLAGS) -fobjc-arc $(UI) $(OBJECTS) $(LIB) $(UI_LIBS) \
		-Wl,-rpath,@executable_path/../Frameworks -Wl,-dead_strip -o $(APP)/MacOS/Lumen
	cp $(PLIST) $(APP)/
	cp $(SCRIPTS) $(APP)/Resources/
	cp $(LIB) $(APP)/Frameworks/
	cp -R $(BUILD)/licenses $(APP)/Resources/
	cp LICENSE $(APP)/Resources/licenses/lumen.txt
	chmod +x $(APP)/Frameworks/libonnxruntime.1.22.0.dylib
	codesign --force --sign "$(SIGN_IDENTITY)" $(APP)/Frameworks/libonnxruntime.1.22.0.dylib
	codesign --force --sign "$(SIGN_IDENTITY)" Lumen.app
	codesign --verify --deep --strict Lumen.app

$(BUILD)/compile-model: tools/compile_model.m
	@mkdir -p $(BUILD)
	$(CC) $(CORE_FLAGS) $< -o $@

compile-model: $(BUILD)/compile-model
	bash tools/deps.sh coreml-model
	$< $(BUILD)/model/MiniLM.mlpackage $(BUILD)/model/MiniLM.mlmodelc

$(BUILD)/coreml.o: src/models/coreml.mm $(MODEL_HEADERS) $(BUILD)/deps
	$(CXX) $(CXXFLAGS) -fobjc-arc $(CORE_TARGET) -c $< -o $@

$(BUILD)/lumen-coreml: $(CORE_OBJECTS) $(BUILD)/coreml-cli.o
	$(CXX) $^ $(CORE_FLAGS) -o $@

coreml-bench: compile-model $(BUILD)/lumen-coreml
	$(BUILD)/lumen-coreml bench

coreml: compile-model $(BUILD)/lumen-coreml $(UI_INPUTS)
	$(BUILD)/lumen-coreml test
	mkdir -p $(CORE_APP)/MacOS $(CORE_APP)/Resources/licenses
	$(CXX) $(CXXFLAGS) $(CORE_FLAGS) $(UI) $(CORE_OBJECTS) $(UI_LIBS) \
		-Wl,-dead_strip -o $(CORE_APP)/MacOS/Lumen
	cp $(PLIST) $(CORE_APP)/
	cp $(SCRIPTS) $(CORE_APP)/Resources/
	cp $(BUILD)/licenses/usearch.txt $(BUILD)/licenses/utf8proc.txt $(CORE_APP)/Resources/licenses/
	cp LICENSE $(CORE_APP)/Resources/licenses/lumen.txt
	cp -R $(BUILD)/model/MiniLM.mlmodelc $(BUILD)/model/vocab.txt $(CORE_APP)/Resources/
	codesign --force --sign "$(SIGN_IDENTITY)" Lumen-CoreML.app
	codesign --verify --deep --strict Lumen-CoreML.app
