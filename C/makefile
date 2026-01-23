CC      := gcc
CFLAGS  := -Wall -Wextra -O2 -pthread
LDFLAGS = -lm
TARGET  := cu_rrc
SRC     := cu_rrc.c

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

clean:
	rm -f $(TARGET)

run: all
	./$(TARGET)



.PHONY: all clean
