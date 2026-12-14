/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package controller

import (
	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	// fieldOwner is the server-side apply field manager and the managed-by label value.
	fieldOwner = "tlm-extended-namespace-operator"

	namespacePrefix = "tenant-"

	labelManagedBy = "app.kubernetes.io/managed-by"
	labelTenant    = "tlm.quantaspace.com/tenant"
	labelPlan      = "tlm.quantaspace.com/plan"
	labelService   = tlmv1alpha1.LabelService

	labelPSAEnforce        = "pod-security.kubernetes.io/enforce"
	labelPSAEnforceVersion = "pod-security.kubernetes.io/enforce-version"
	psaLevel               = "restricted"
	// psaVersion matches the Kubernetes minor of the kind node and k8s.io/api.
	psaVersion = "v1.37"

	labelNamespaceName = "kubernetes.io/metadata.name"
	labelAppName       = "app.kubernetes.io/name"

	keyKind = "kind"
	keyName = "name"

	envoyNamespace      = "envoy-gateway-system"
	observabilityNS     = "platform-observability"
	kubeSystemNamespace = "kube-system"

	collectorName        = "otel-collector"
	collectorExternalDNS = "otel-collector.platform-observability.svc.cluster.local"
	otlpGRPCPort         = 4317
	otlpHTTPPort         = 4318
	dnsPort              = 53

	// The platform SMTP server; nothing in a tenant reaches its web UI.
	mailNamespace = "platform-mail"
	mailPodName   = "mailpit"
	smtpPort      = 1025

	// tenantOperatorBinding grants the tenant operator Secret access in the tenant namespace (brief 2.2).
	tenantOperatorBinding = "tlm-tenant-operator"

	policyFromTenantOperator = "allow-from-tenant-operator"
	policyEgressMail         = "allow-egress-platform-mail"

	// CloudNativePG is platform infrastructure; its operator manages Postgres pods in tenant namespaces (ADR 0001 decision 28).
	cnpgNamespace    = "cnpg-system"
	labelCNPGCluster = "cnpg.io/cluster"
	cnpgOperatorName = "cloudnative-pg"
	cnpgStatusPort   = 8000
	postgresPort     = 5432

	// apiServerSlice* name the EndpointSlice the API server publishes for the kubernetes Service.
	apiServerSliceNamespace = "default"
	apiServerSliceName      = "kubernetes"

	issuerName = "platform-ca"

	certDuration    = "2160h" // 90 days
	certRenewBefore = "720h"  // 30 days

	quotaName      = "tenant-quota"
	limitRangeName = "tenant-limits"
)

var certificateGVK = schema.GroupVersionKind{Group: "cert-manager.io", Version: "v1", Kind: "Certificate"}

func tenantNamespace(tenantName string) string { return namespacePrefix + tenantName }
