CC ?= cc
PKG_CONFIG ?= pkg-config

CORE_DIR := ../app/Sources/PadLinkShareEngine/Core
CORE_INCLUDE := $(CORE_DIR)/include

CFLAGS ?= -O2 -g
WARNINGS := -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes
DEFINES := -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE
COMMON_FLAGS := -std=c11 $(WARNINGS) $(DEFINES) -Isrc -I$(CORE_INCLUDE) $(CFLAGS)

ifeq ($(shell $(PKG_CONFIG) --exists libusb-1.0 && echo yes),yes)
LIBUSB_CFLAGS := $(shell $(PKG_CONFIG) --cflags libusb-1.0)
LIBUSB_LIBS := $(shell $(PKG_CONFIG) --libs libusb-1.0)
else
$(error pkg-config could not find libusb-1.0; install libusb separately (this build never installs packages))
endif

BUILD_DIR := build
BIN := $(BUILD_DIR)/padlink-share
WIRE_TEST := $(BUILD_DIR)/test_wire
USB_RELEASE_TEST := $(BUILD_DIR)/test_usb_libusb_release
DESCRIPTOR_TEST := $(BUILD_DIR)/test_accessory_descriptor
SERVER_STOP_TEST := $(BUILD_DIR)/test_server_stop

CORE_SOURCES := $(CORE_DIR)/src/usbip_server.c $(CORE_DIR)/src/usbip_wire.c \
                $(CORE_DIR)/src/usb_mock.c $(CORE_DIR)/src/steam_controller_allowlist.c \
                $(CORE_DIR)/src/share_listen_address.c $(CORE_DIR)/src/padlink_accessory_descriptor.c
SERVER_SOURCES := src/main.c $(CORE_SOURCES) src/usb_libusb.c
WIRE_TEST_SOURCES := tests/test_wire.c $(CORE_DIR)/src/usbip_wire.c \
                     $(CORE_DIR)/src/steam_controller_allowlist.c \
                     $(CORE_DIR)/src/share_listen_address.c
USB_RELEASE_TEST_SOURCES := tests/test_usb_libusb_release.c tests/fake_libusb.c \
                            $(CORE_DIR)/src/steam_controller_allowlist.c
DESCRIPTOR_TEST_SOURCES := tests/test_accessory_descriptor.c \
                           $(CORE_DIR)/src/padlink_accessory_descriptor.c \
                           $(CORE_DIR)/src/steam_controller_allowlist.c
SERVER_STOP_TEST_SOURCES := tests/test_server_stop.c $(CORE_DIR)/src/usbip_server.c \
                           $(CORE_DIR)/src/usbip_wire.c $(CORE_DIR)/src/usb_mock.c \
                           $(CORE_DIR)/src/steam_controller_allowlist.c \
                           $(CORE_DIR)/src/share_listen_address.c
CORE_HEADERS := $(wildcard $(CORE_INCLUDE)/*.h)

.PHONY: all test clean

all: $(BIN)

$(BIN): $(SERVER_SOURCES) $(CORE_HEADERS)
	@mkdir -p $(BUILD_DIR)
	$(CC) $(COMMON_FLAGS) $(LIBUSB_CFLAGS) $(SERVER_SOURCES) $(LIBUSB_LIBS) -pthread -o $@

$(WIRE_TEST): $(WIRE_TEST_SOURCES) $(CORE_HEADERS)
	@mkdir -p $(BUILD_DIR)
	$(CC) $(COMMON_FLAGS) $(WIRE_TEST_SOURCES) -o $@

$(USB_RELEASE_TEST): $(USB_RELEASE_TEST_SOURCES) src/usb_libusb.c $(CORE_INCLUDE)/usb_backend.h \
                      $(CORE_INCLUDE)/steam_controller_allowlist.h tests/fake_libusb/libusb.h \
                      tests/fake_libusb/fake_libusb.h
	@mkdir -p $(BUILD_DIR)
	$(CC) $(COMMON_FLAGS) -DCANCEL_DRAIN_TIMEOUT_SECONDS=1 -Itests/fake_libusb \
		$(USB_RELEASE_TEST_SOURCES) -pthread -o $@

$(DESCRIPTOR_TEST): $(DESCRIPTOR_TEST_SOURCES) $(CORE_INCLUDE)/padlink_accessory_descriptor.h \
                     $(CORE_INCLUDE)/usb_backend.h $(CORE_INCLUDE)/usbip_wire.h \
                     $(CORE_INCLUDE)/steam_controller_allowlist.h
	@mkdir -p $(BUILD_DIR)
	$(CC) $(COMMON_FLAGS) $(DESCRIPTOR_TEST_SOURCES) -o $@

$(SERVER_STOP_TEST): $(SERVER_STOP_TEST_SOURCES) $(CORE_HEADERS)
	@mkdir -p $(BUILD_DIR)
	$(CC) $(COMMON_FLAGS) $(SERVER_STOP_TEST_SOURCES) -pthread -o $@

test: $(BIN) $(WIRE_TEST) $(USB_RELEASE_TEST) $(DESCRIPTOR_TEST) $(SERVER_STOP_TEST)
	./$(WIRE_TEST)
	./$(USB_RELEASE_TEST)
	./$(DESCRIPTOR_TEST)
	./$(SERVER_STOP_TEST)
	python3 tests/test_usbip.py

clean:
	rm -rf $(BUILD_DIR)
