---
title: "Stateless API on ECS: JWT, data isolation and rate limiting"
description: "How running two tasks behind a load balancer shaped the design of authentication, per-user data isolation and the login attempt limit"
date: 2026-08-23 10:00:00 -0300
ref: api-stateless-ecs
categories: [Backend, Arquitetura]
tags: [java, spring-boot, jwt, spring-security, aws, ecs, seguranca]
image:
  path: /assets/img/posts/2026-08-23-api-stateless-ecs-jwt-isolamento-rate-limit/api-stateless-ecs-jwt.webp
  alt: "Three pillars of the API on ECS: JWT authentication, data isolation and rate limiting"
---

Hey everyone!

In the [previous post](/en/posts/production-infra-personal-project-aws-terraform/) I talked about the infrastructure of [Budget Planner](https://github.com/rogerbertan/budget-planner): a pipeline that authenticates with OIDC, the Terraform bootstrap problem, and the US$100 monthly bill.

Now I look at the other side. This post covers three decisions in the application that look like framework choices, but the infrastructure design shaped them. The most interesting one is the last, because it does not work perfectly and I decided to keep it that way.

---

## Stateless because the infrastructure is stateless

The API validates a JWT on every request, and no session is stored anywhere. This was not a preference. It was a consequence of this line:

```hcl
resource "aws_ecs_service" "budgetplanner_service" {
  desired_count = 2
  launch_type   = "FARGATE"

  network_configuration {
    subnets         = [for subnet in aws_subnet.private : subnet.id]
    security_groups = [aws_security_group.ecs.id]
  }
}
```
{: file='infra/ecs.tf' }

There are two tasks, in different subnets, behind a load balancer that spreads the requests between them. A user can log in on task A and send the next request to task B.

With an in-memory session, the second request does not find the session and the user is logged out. The options would be sticky sessions, which tie the user to one instance and break when that task dies, or a shared store, which is one more component to maintain and pay for.

A signed token removes the need for both. Any task can validate any token, because validation only depends on the signature, not on local state.

The configuration makes this explicit:

```java
@Bean
public SecurityFilterChain securityFilterChain(HttpSecurity http) {
    return http
            .csrf(csrf -> csrf.disable())
            .sessionManagement(session -> session.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
            .authorizeHttpRequests(authorize -> authorize
                    .requestMatchers(HttpMethod.POST, "/api/v1/auth/**").permitAll()
                    .requestMatchers(HttpMethod.GET, "/api/v1/health").permitAll()
                    .anyRequest().authenticated())
            .addFilterBefore(loginRateLimitFilter, UsernamePasswordAuthenticationFilter.class)
            .addFilterBefore(securityFilter, UsernamePasswordAuthenticationFilter.class)
            .build();
}
```
{: file='src/main/java/com/bertan/budgetplanner/config/SecurityConfig.java' }

`SessionCreationPolicy.STATELESS` tells Spring to never create or read an `HttpSession`. The two `addFilterBefore` calls place my own filters before the point where Spring would handle form login.

The filter runs before any controller. When the token is valid, it puts the user into the security context:

```java
@Override
protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain filterChain) throws ServletException, IOException {
    String authorizationHeader = request.getHeader("Authorization");
    if (Strings.isNotBlank(authorizationHeader) && authorizationHeader.startsWith("Bearer ")) {
        String token = authorizationHeader.substring("Bearer ".length());
        Optional<JWTUserData> optUser = tokenConfig.validateToken(token);

        if (optUser.isPresent()) {
            JWTUserData userData = optUser.get();
            List<SimpleGrantedAuthority> authorities = List.of(
                    new SimpleGrantedAuthority("ROLE_" + userData.role().name()));
            UsernamePasswordAuthenticationToken authenticationToken = new UsernamePasswordAuthenticationToken(
                    userData, null, authorities);
            SecurityContextHolder.getContext().setAuthentication(authenticationToken);
        }
    }
    filterChain.doFilter(request, response);
}
```
{: file='src/main/java/com/bertan/budgetplanner/config/SecurityFilter.java' }

`JWTUserData` is a record with `userId`, `email` and `role`. This is the object that the controllers receive later, and it is the reason the next section works.

> The trade-off of being stateless: you cannot revoke a signed token before it expires. Logout deletes the token on the client, but if someone intercepted it, it stays valid until `expiresAt`. If you need immediate revocation, you end up needing a blocklist, and then you have shared state again.
{: .prompt-warning }

---

## Isolation in the query, not after it

Filtering by user after loading everything from the database is a mistake that works in development and leaks data in production. With one hundred rows, nobody notices. With one million, the database does twice the work, and one forgotten `if` in a new code path is enough to show another person's data in the response.

Each aggregation exists in two versions, and the difference is one line of JPQL:

```java
Page<Transaction> findAllByUserId(Long userId, Pageable pageable);

Optional<Transaction> findByIdAndUserId(Long id, Long userId);

@Query("SELECT COALESCE(SUM(t.amount), 0) FROM Transaction t " +
        "WHERE t.type = :type")
BigDecimal sumAmountByType(@Param("type") Type type);

@Query("SELECT COALESCE(SUM(t.amount), 0) FROM Transaction t " +
        "WHERE t.type = :type " +
        "AND t.user.id = :userId")
BigDecimal sumAmountByTypeAndUserId(@Param("type") Type type, @Param("userId") Long userId);
```
{: file='src/main/java/com/bertan/budgetplanner/repository/TransactionRepository.java' }

`AND t.user.id = :userId` goes inside the `WHERE`, so the database never reads other people's rows. This matters even more in aggregations: a `SUM` without the filter would add up everyone's transactions, and no in-memory filter afterwards could fix the result.

The choice between the two versions happens in the service, and that is the only place where it exists:

```java
private Transaction findOwnedOrAnyIfAdmin(Long id, JWTUserData principal) {

    if (principal.role() == Role.ADMIN) {
        return transactionRepository.findById(id)
                .orElseThrow(() -> new ResourceNotFoundException("Transaction", id.toString()));
    }

    return transactionRepository.findByIdAndUserId(id, principal.userId())
            .orElseThrow(() -> new ResourceNotFoundException("Transaction", id.toString()));
}
```
{: file='src/main/java/com/bertan/budgetplanner/service/TransactionService.java' }

A regular user searches by `id` **and** `userId` at the same time. If the id exists but belongs to someone else, the result is `Optional.empty()`, which becomes the same 404 as an id that does not exist. This is not just convenient: a 403 would tell an attacker that the record exists.

The detail that closes the chain is where the `userId` comes from. It never comes from the request:

```java
@GetMapping("/{id}")
public ResponseEntity<TransactionResponse> getTransactionById(
        @PathVariable Long id,
        @AuthenticationPrincipal JWTUserData principal) {

    return ResponseEntity.ok(transactionService.getTransactionById(id, principal));
}
```
{: file='src/main/java/com/bertan/budgetplanner/controller/TransactionController.java' }

`@AuthenticationPrincipal` takes the object that the filter put into the context, based on the signed token. If the `userId` came from a query parameter, changing the number would be enough to read someone else's data. Because it comes from the token, changing it breaks the signature.

Since every query now filters by this column, the column needs an index:

```sql
ALTER TABLE transactions
    ADD COLUMN user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE;

CREATE INDEX idx_transactions_user_id ON transactions(user_id);
```
{: file='src/main/resources/db/migration/V5__Add_user_id_to_transactions_table.sql' }
{: .nolineno }

---

## Rate limiting and where it breaks

Login is limited to five attempts per minute per IP, using Bucket4j, and it returns 429 when the limit is reached:

```java
private Bucket createLoginBucket() {
    return Bucket.builder()
            .addLimit(limit -> limit
                    .capacity(5)
                    .refillGreedy(5, Duration.ofMinutes(1)))
            .build();
}

private final Map<String, Bucket> buckets = new ConcurrentHashMap<>();

private String resolveUserIp(HttpServletRequest request) {
    String forwardedFor = request.getHeader("X-Forwarded-For");
    if (forwardedFor != null && !forwardedFor.isBlank()) {
        return forwardedFor.split(",")[0].trim();
    } else {
        return request.getRemoteAddr();
    }
}
```
{: file='src/main/java/com/bertan/budgetplanner/config/LoginRateLimitFilter.java' }

`X-Forwarded-For` is there because the application runs behind the ALB. Without it, `getRemoteAddr()` would return the IP of the load balancer, and every user in the world would share the same bucket.

The next part matters more than the implementation. Look at the `ConcurrentHashMap`: the state lives in the JVM memory.

> Because ECS runs two tasks, the limit is **per instance**, not global. An attacker whose requests alternate between the two tasks gets, in practice, ten attempts per minute instead of five. Every deploy also resets the counters, because the tasks are replaced.
{: .prompt-warning }

A real fix would move the buckets to a shared backend, like Redis on ElastiCache, so all instances count in the same place. Bucket4j supports this, so the change would be more about infrastructure than code.

For a project of this size, the trade-off is worth it: five attempts per instance still stops a naive brute-force attack, and running Redis is not justified. But this is a decision about scale, not a solution. In production with real data, the right path would be to move out of the JVM memory.

Using the IP as the key also has a cost: it does not stop one IP from trying one password against many different users, because the limit is not per account. It covers the most common case, but it is not protection per credential.

---

## Conclusion

The three decisions came from the same place. Two tasks behind a load balancer turn any local state into a trap: an in-memory session logs the user out, and an in-memory bucket multiplies the limit by the number of instances. The difference is that for authentication I removed the state, and for rate limiting I kept it, knowing the cost.

This is the difference worth writing down. A documented limit is a decision. A limit nobody noticed is a false guarantee that someone will trust later.

If you run more than one instance of anything, it is worth looking for places where state still lives in memory, and writing down what happens when the request goes to the other instance.

---

## Technical references

* [Budget Planner repository](https://github.com/rogerbertan/budget-planner). Full code of the API, with the decisions documented in the README.
* [Production infrastructure for a personal project](/en/posts/production-infra-personal-project-aws-terraform/). The previous post in this series, about OIDC, Terraform and cost on AWS.
* [Spring Security: Stateless Authentication](https://docs.spring.io/spring-security/reference/servlet/authentication/session-management.html). Official reference about session creation policies.
* [OWASP Authentication Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Authentication_Cheat_Sheet.html). Source of the five-attempts-per-minute reference for login.
* [Bucket4j: Distributed facilities](https://bucket4j.com/). Documentation for the token bucket library, including distributed backends.
* [JSON Web Token Best Current Practices (RFC 8725)](https://datatracker.ietf.org/doc/html/rfc8725). Best practices for using JWT, including the limits of revocation.
