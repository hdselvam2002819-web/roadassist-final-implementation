from django.urls import path

from .views import (
    FaultAreaListView,
    IssueCategoryListView,
    IssueReportDetailView,
    IssueReportListView,
    IssueReportOutcomeView,
    StructuredIssueCategoryListView,
    StructuredQuestionsView,
    StructuredSkipView,
    StructuredTroubleshootView,
    TroubleshootView,
)

app_name = "diagnostics"


urlpatterns = [
    path(
        "v1/categories/",
        StructuredIssueCategoryListView.as_view(),
        name="structured-category-list",
    ),
    path(
        "v1/questions/",
        StructuredQuestionsView.as_view(),
        name="structured-questions",
    ),
    path(
        "v1/troubleshoot/",
        StructuredTroubleshootView.as_view(),
        name="structured-troubleshoot",
    ),
    path(
        "v1/skip/",
        StructuredSkipView.as_view(),
        name="structured-skip",
    ),
    path(
        "categories/",
        IssueCategoryListView.as_view(),
        name="category-list",
    ),
    path(
        "fault-areas/",
        FaultAreaListView.as_view(),
        name="fault-area-list",
    ),
    path(
        "troubleshoot/",
        TroubleshootView.as_view(),
        name="troubleshoot",
    ),
    path(
        "reports/",
        IssueReportListView.as_view(),
        name="report-list",
    ),
    path(
        "reports/<int:pk>/",
        IssueReportDetailView.as_view(),
        name="report-detail",
    ),
    path(
        "reports/<int:pk>/outcome/",
        IssueReportOutcomeView.as_view(),
        name="report-outcome",
    ),
]
