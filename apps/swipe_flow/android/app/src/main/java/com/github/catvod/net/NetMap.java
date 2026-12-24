package com.github.catvod.net;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.function.Consumer;

/** Lightweight parallel mapper used by Net's map/batch helpers. */
public final class NetMap<T, R> {

    private final List<T> items;
    private final Net.Mapper<T, R> mapper;
    private final int limit;
    private final Consumer<NetMap<?, ?>> complete;
    private volatile boolean cancelled;

    public NetMap(List<T> items, Net.Mapper<T, R> mapper, int limit, Consumer<NetMap<?, ?>> complete) {
        this.items = items == null ? new ArrayList<>() : new ArrayList<>(items);
        this.mapper = mapper;
        this.limit = Math.max(1, limit);
        this.complete = complete;
    }

    public CompletableFuture<List<R>> start() {
        return CompletableFuture.supplyAsync(() -> {
            try {
                List<R> values = new ArrayList<>(Collections.nCopies(items.size(), null));
                for (int i = 0; i < items.size(); i++) {
                    if (cancelled) throw new CompletionException(new java.io.InterruptedIOException("Map cancelled"));
                    values.set(i, mapper.apply(items.get(i), i));
                }
                if (complete != null) complete.accept(this);
                return values;
            } catch (CompletionException e) {
                throw e;
            } catch (Exception e) {
                throw new CompletionException(e);
            }
        });
    }

    public void cancel() {
        cancelled = true;
    }
}
