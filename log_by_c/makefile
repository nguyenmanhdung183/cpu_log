CC      := gcc
CFLAGS  := -O2 -Wall -Wextra -std=gnu11
LDFLAGS :=
TARGET  := cpu_log_rrc
SRC     := cpu_log_rrc.c

.PHONY: all clean run debug

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) $^ -o $@ $(LDFLAGS)

run: $(TARGET)
	./$(TARGET) 0.5

debug:
	$(CC) -g -O0 -Wall -Wextra -std=gnu11 $(SRC) -o $(TARGET)_dbg

kill:
	pkill -f ./$(TARGET)

clean:
	rm -f $(TARGET) $(TARGET)_dbg
