package com.demo.rail.config;

import com.demo.rail.service.InstanceIdentityService;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

@Component
public class InstanceHeaderFilter extends OncePerRequestFilter {

    private final InstanceIdentityService instanceIdentityService;

    public InstanceHeaderFilter(InstanceIdentityService instanceIdentityService) {
        this.instanceIdentityService = instanceIdentityService;
    }

    @Override
    protected void doFilterInternal(
            HttpServletRequest request,
            HttpServletResponse response,
            FilterChain filterChain
    ) throws ServletException, IOException {
        response.setHeader("X-Responding-Pod", instanceIdentityService.getPodName());
        response.setHeader("X-Responding-Node", instanceIdentityService.getNodeName());
        response.setHeader("X-Instance-Id", instanceIdentityService.getInstanceId());
        filterChain.doFilter(request, response);
    }
}
