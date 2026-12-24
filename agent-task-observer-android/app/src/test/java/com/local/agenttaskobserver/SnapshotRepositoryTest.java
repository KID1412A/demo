package com.local.agenttaskobserver;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.mockito.Mockito.when;

import android.content.Context;
import android.content.SharedPreferences;

import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.mockito.Mock;
import org.mockito.junit.MockitoJUnitRunner;

import java.lang.reflect.Method;
import java.net.HttpURLConnection;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import kotlin.Pair;
import kotlin.Unit;
import kotlin.jvm.functions.Function1;
import kotlin.jvm.functions.Function2;

@RunWith(MockitoJUnitRunner.class)
public class SnapshotRepositoryTest {
    @Mock private Context context;
    @Mock private SharedPreferences preferences;

    private final ExecutorService callers = Executors.newCachedThreadPool();

    @Before
    public void setUp() {
        resetRepository();
        when(context.getApplicationContext()).thenReturn(context);
        when(context.getSharedPreferences("ato_android_prefs", Context.MODE_PRIVATE))
                .thenReturn(preferences);
        when(preferences.getString("active_mode", AccessMode.PRIVATE.getKey()))
                .thenReturn(AccessMode.PRIVATE.getKey());
        when(preferences.getString("url_private", null)).thenReturn("http://192.0.2.1:17865");
        when(preferences.getString("token_private", "")).thenReturn("synthetic-token");
    }

    @After
    public void tearDown() {
        setRequest((endpoint, onConnection) ->
                ConfigStore.INSTANCE.httpGet(
                        endpoint.apiUrl("/api/snapshot"), endpoint.getToken(), 3500, onConnection));
        callers.shutdownNow();
        resetRepository();
    }

    @Test
    public void testSnapshot_正常响应在两秒内复用缓存() {
        AtomicInteger calls = new AtomicInteger();
        setRequest((endpoint, onConnection) -> {
            calls.incrementAndGet();
            return new Pair<>(200, body("current"));
        });

        SnapshotRepository.Result first = SnapshotRepository.INSTANCE.snapshot(context, false);
        SnapshotRepository.Result second = SnapshotRepository.INSTANCE.snapshot(context, false);

        assertTrue(first.getRequestSucceeded());
        assertTrue(second.getRequestSucceeded());
        assertEquals(1, calls.get());
    }

    @Test
    public void testSnapshot_HTTP失败后下一次请求能够恢复() {
        AtomicInteger calls = new AtomicInteger();
        setRequest((endpoint, onConnection) -> {
            if (calls.incrementAndGet() == 1) return new Pair<>(503, "unavailable");
            return new Pair<>(200, body("recovered"));
        });

        SnapshotRepository.Result failed = SnapshotRepository.INSTANCE.snapshot(context, false);
        SnapshotRepository.Result recovered = SnapshotRepository.INSTANCE.snapshot(context, false);

        assertFalse(failed.getRequestSucceeded());
        assertEquals("HTTP 503", failed.getError());
        assertTrue(recovered.getRequestSucceeded());
        assertEquals(2, calls.get());
    }

    @Test
    public void testSnapshot_等待超时后取消旧请求并重新连接() throws Exception {
        CountDownLatch firstStarted = new CountDownLatch(1);
        CountDownLatch releaseFirst = new CountDownLatch(1);
        AtomicInteger calls = new AtomicInteger();
        setRequest((endpoint, onConnection) -> {
            int call = calls.incrementAndGet();
            if (call == 1) {
                firstStarted.countDown();
                awaitRelease(releaseFirst);
                return new Pair<>(200, body("old"));
            }
            return new Pair<>(200, body("new"));
        });

        Future<SnapshotRepository.Result> waiting = callers.submit(
                () -> SnapshotRepository.INSTANCE.snapshot(context, false));
        try {
            assertTrue(firstStarted.await(2, TimeUnit.SECONDS));
            SnapshotRepository.Result timedOut = waiting.get(12, TimeUnit.SECONDS);
            assertFalse(timedOut.getRequestSucceeded());
            assertEquals("等待同步超时", timedOut.getError());

            SnapshotRepository.Result reconnected = SnapshotRepository.INSTANCE.snapshot(context, true);
            assertTrue(reconnected.getRequestSucceeded());
            assertEquals("new", new JSONObject(reconnected.getBody())
                    .getJSONArray("tasks").getJSONObject(0).getString("title"));
            assertEquals(2, calls.get());
        } finally {
            releaseFirst.countDown();
        }
    }

    @Test
    public void testSnapshot_地址变化后不复用旧地址的请求() throws Exception {
        CountDownLatch firstStarted = new CountDownLatch(1);
        CountDownLatch releaseFirst = new CountDownLatch(1);
        AtomicInteger calls = new AtomicInteger();
        setRequest((endpoint, onConnection) -> {
            int call = calls.incrementAndGet();
            if (call == 1) {
                firstStarted.countDown();
                awaitRelease(releaseFirst);
                return new Pair<>(200, body("old"));
            }
            assertEquals("http://192.0.2.2:17865", endpoint.getBaseUrl());
            return new Pair<>(200, body("new-endpoint"));
        });

        callers.submit(() -> SnapshotRepository.INSTANCE.snapshot(context, false));
        try {
            assertTrue(firstStarted.await(2, TimeUnit.SECONDS));
            when(preferences.getString("url_private", null)).thenReturn("http://192.0.2.2:17865");
            Future<SnapshotRepository.Result> newCall = callers.submit(
                    () -> SnapshotRepository.INSTANCE.snapshot(context, true));
            SnapshotRepository.Result result = newCall.get(3, TimeUnit.SECONDS);
            assertTrue(result.getRequestSucceeded());
            assertEquals("new-endpoint", new JSONObject(result.getBody())
                    .getJSONArray("tasks").getJSONObject(0).getString("title"));
            assertEquals(2, calls.get());
        } finally {
            releaseFirst.countDown();
        }
    }

    private static void awaitRelease(CountDownLatch latch) {
        try {
            latch.await(20, TimeUnit.SECONDS);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new AssertionError(error);
        }
    }

    private static void setRequest(
            Function2<ModeEndpoint, Function1<HttpURLConnection, Unit>, Pair<Integer, String>> request) {
        try {
            for (Method method : SnapshotRepository.class.getDeclaredMethods()) {
                if (method.getName().startsWith("setSnapshotRequest$")
                        && method.getParameterCount() == 1) {
                    method.setAccessible(true);
                    method.invoke(SnapshotRepository.INSTANCE, request);
                    return;
                }
            }
            throw new AssertionError("snapshotRequest setter not found");
        } catch (ReflectiveOperationException error) {
            throw new AssertionError(error);
        }
    }

    private static String body(String title) {
        return "{\"tasks\":[{\"title\":\"" + title + "\"}],\"quotas\":[]}";
    }

    private static void resetRepository() {
        setField("cachedBody", null);
        setField("cachedEndpoint", null);
        setField("lastSuccessAtMs", 0L);
        setField("inFlight", null);
    }

    private static void setField(String name, Object value) {
        try {
            java.lang.reflect.Field field = SnapshotRepository.class.getDeclaredField(name);
            field.setAccessible(true);
            field.set(SnapshotRepository.INSTANCE, value);
        } catch (ReflectiveOperationException error) {
            throw new AssertionError(error);
        }
    }
}
