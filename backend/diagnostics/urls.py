from django.urls import path

from .views import (
    FaultAreaListView,
    IssueCategoryListView,
    IssueReportDetailView,
    IssueReportListView,
    IssueReportOutcomeView,
    TroubleshootView,
)


app_name = 'diagnostics'


urlpatterns = [
    path(
        'categories/',
        IssueCategoryListView.as_view(),
        name='category-list',
    ),
    path(
        'fault-areas/',
        FaultAreaListView.as_view(),
        name='fault-area-list',
    ),
    path(
        'troubleshoot/',
        TroubleshootView.as_view(),
        name='troubleshoot',
    ),
    path(
        'reports/',
        IssueReportListView.as_view(),
        name='report-list',
    ),
    path(
        'reports/<int:pk>/',
        IssueReportDetailView.as_view(),
        name='report-detail',
    ),
    path(
        'reports/<int:pk>/outcome/',
        IssueReportOutcomeView.as_view(),
        name='report-outcome',
    ),
]