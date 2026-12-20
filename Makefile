BUILD = .build
SIGN_IDENTITY ?= -
FLAGS = -O3 -DNDEBUG -fvisibility=hidden -isystem $(BUILD)/include
CXXFLAGS += $(FLAGS) -std=c++20 -Wall -Wextra
COMMON = $(BUILD)/engine.o $(BUILD)/utf8proc.o
OBJECTS = $(COMMON) $(BUILD)/model.o
CORE_OBJECTS = $(BUILD)/coreml-engine.o $(BUILD)/coreml-utf8proc.o $(BUILD)/coreml.o
ifeq ($(shell uname -m),x86_64)
CXXFLAGS += -march=native
endif
APP = Lumen.app/Contents
CORE_APP = Lumen-CoreML.app/Contents
EXTENSIONS = commands.mm chrome.mm spotify.mm
UI = mac.mm palette.mm $(EXTENSIONS) spotify_store.mm
SCRIPTS = chrome.js spotify.js
UI_INPUTS = $(UI) palette.h commands.h spotify_store.h session.hpp $(SCRIPTS) Info.plist LICENSE
UI_LIBS = -framework AppKit -framework Carbon -framework QuartzCore -framework WebKit -framework AuthenticationServices -framework Security -lsqlite3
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

.PHONY: all app model test test-extensions bench compile-model coreml coreml-bench
$(BUILD)/deps: deps.sh
	bash deps.sh headers
	touch $@

$(BUILD)/ort-deps: deps.sh
	bash deps.sh ort
	touch $@

$(BUILD)/model.o $(BUILD)/optimize.o: $(BUILD)/ort-deps
$(BUILD)/model.o: tokenizer.hpp

$(BUILD)/optimize: $(BUILD)/optimize.o $(BUILD)/model.o $(BUILD)/utf8proc.o
	$(CXX) $^ $(LIB) $(RPATH) -o $@

model: $(BUILD)/optimize
	bash deps.sh model
	$(BUILD)/optimize
ifeq ($(shell uname -s),Darwin)
	mkdir -p -m 700 "$(HOME)/Library/Application Support/Lumen/native"
	cp $(BUILD)/model/vocab.txt $(BUILD)/model/minilm-int8-v1.ort "$(HOME)/Library/Application Support/Lumen/native/"
endif

$(BUILD)/coreml-utf8proc.o: FLAGS += $(CORE_TARGET)
$(BUILD)/utf8proc.o $(BUILD)/coreml-utf8proc.o: $(BUILD)/deps
	$(CC) $(FLAGS) -c $(BUILD)/include/utf8proc.c -o $@

$(BUILD)/coreml-%.o: %.cpp engine.hpp vector.hpp $(BUILD)/deps
	$(CXX) $(CXXFLAGS) $(CORE_TARGET) -c $< -o $@

$(BUILD)/%.o: %.cpp engine.hpp vector.hpp $(BUILD)/deps
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(BUILD)/lumen: $(OBJECTS) $(BUILD)/cli.o
	$(CXX) $^ $(LIB) $(RPATH) -o $@

test: $(BUILD)/lumen model
	$(BUILD)/lumen test

test-extensions:
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fobjc-arc commands_test.mm $(EXTENSIONS) $(UI_LIBS) -o $(BUILD)/test-extensions
	$(BUILD)/test-extensions

bench: $(BUILD)/lumen model
	$(BUILD)/lumen bench

app: $(OBJECTS) $(UI_INPUTS)
	mkdir -p $(APP)/MacOS $(APP)/Frameworks $(APP)/Resources
	$(CXX) $(CXXFLAGS) -fobjc-arc $(UI) $(OBJECTS) $(LIB) $(UI_LIBS) \
		-Wl,-rpath,@executable_path/../Frameworks -Wl,-dead_strip -o $(APP)/MacOS/Lumen
	cp Info.plist $(APP)/
	cp $(SCRIPTS) $(APP)/Resources/
	cp $(LIB) $(APP)/Frameworks/
	cp -R $(BUILD)/licenses $(APP)/Resources/
	cp LICENSE $(APP)/Resources/licenses/lumen.txt
	chmod +x $(APP)/Frameworks/libonnxruntime.1.22.0.dylib
	codesign --force --sign "$(SIGN_IDENTITY)" $(APP)/Frameworks/libonnxruntime.1.22.0.dylib
	codesign --force --sign "$(SIGN_IDENTITY)" Lumen.app
	codesign --verify --deep --strict Lumen.app

$(BUILD)/compile-model: compile_model.m
	@mkdir -p $(BUILD)
	$(CC) $(CORE_FLAGS) $< -o $@

compile-model: $(BUILD)/compile-model
	bash deps.sh coreml-model
	$< $(BUILD)/model/MiniLM.mlpackage $(BUILD)/model/MiniLM.mlmodelc

$(BUILD)/coreml.o: coreml.mm engine.hpp tokenizer.hpp $(BUILD)/deps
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
	cp Info.plist $(CORE_APP)/
	cp $(SCRIPTS) $(CORE_APP)/Resources/
	cp $(BUILD)/licenses/usearch.txt $(BUILD)/licenses/utf8proc.txt $(CORE_APP)/Resources/licenses/
	cp LICENSE $(CORE_APP)/Resources/licenses/lumen.txt
	cp -R $(BUILD)/model/MiniLM.mlmodelc $(BUILD)/model/vocab.txt $(CORE_APP)/Resources/
	codesign --force --sign "$(SIGN_IDENTITY)" Lumen-CoreML.app
	codesign --verify --deep --strict Lumen-CoreML.app
