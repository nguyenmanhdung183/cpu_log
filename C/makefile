CC      := gcc
CFLAGS  := -Wall -Wextra -O2 -pthread
TARGET  := cu_rrc
SRC     := cu_rrc.c

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) -o $@ $^

clean:
	rm -f $(TARGET)

run: all
	./$(TARGET)



.PHONY: all clean
